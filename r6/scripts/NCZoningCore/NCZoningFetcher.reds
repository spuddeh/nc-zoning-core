// ======================================================================================
// Mod Name: NCZoningCore
// File: NCZoningFetcher.reds
// Author: Spuddeh
// Description: NCZoningFetcher - the network lifecycle. A ScriptableSystem (so it has
//              GetGameInstance() for DelaySystem). On Session/Ready it fetches /v1/locations
//              once per game launch through RedFunctions.Http and swaps NCZoningService's live
//              store. Retries x3.
//
//              Web requests are the PLAYER'S to turn on: RedFunctions sends one only when
//              red4ext\plugins\RedFunctions\RedFunctions.ini has allowHttpConnections = true
//              and lists api.nczoning.net as an allowedHost. Until then the session serves only
//              the cached or hand-placed locations.json, and the status sentence says how to
//              turn requests on.
// Mod Version: 1.3.0
// Credits: psiberx (Codeware), DigitalVixen (RedFunctions)
// ======================================================================================

module NCZoning.Core

import NCZoning.Data.*
// Version marker: requires RedFunctions 0.20.0, where RedFunctions.Http arrives. RedRequire names
// that version when an older RedFunctions fails the compile.
import RedFunctions.Api0_20_0.*
import RedFunctions.Http.*
import RedFunctions.Json.*

public func NCZ_ApiUrl() -> String { return "https://api.nczoning.net/v1/locations"; }

// The ETag without a weak-validator prefix. A compressed response carries W/"<tag>", and the
// registry answers 304 only to the plain "<tag>" in If-None-Match.
public func NCZ_StrongEtag(etag: String) -> String {
  if StrBeginsWith(etag, "W/") {
    return StrMid(etag, 2);
  }
  return etag;
}

// The whole fix, for the log. RedFunctions' own refusal names only the first setting that blocks
// the request, so a player who follows it alone is refused again for the missing host.
public func NCZ_TurnOnRequests() -> String {
  return "To download the registry, set allowHttpConnections = true and add allowedHost = api.nczoning.net in red4ext\\plugins\\RedFunctions\\RedFunctions.ini, then restart the game.";
}

// True when RedFunctions.ini lets a request to the registry go out. Surfaced on the public API as
// IsHttpAvailable(). Read live: the ini is the player's, and RedFunctions reads it at launch.
public func NCZHttpAvailable() -> Bool {
  return StrLen(HttpClient.Refusal(NCZ_ApiUrl())) == 0;
}

// Receives the finished call. HttpWatch polls on the DelaySystem, so OnHttpDone runs on the game
// thread and may touch game state directly.
public class NCZHttpListener extends HttpListener {
  public let m_fetcher: wref<NCZoningFetcher>;

  public func OnHttpDone(call: ref<HttpCall>) -> Void {
    if IsDefined(this.m_fetcher) {
      this.m_fetcher.OnHttpDone(call);
    }
  }
}

public class NCZoningFetcher extends ScriptableSystem {
  private let m_gi: GameInstance;   // captured on the game thread; used to arm the bounce
  private let m_done: Bool;         // one fetch per game launch (system persists across saves)
  private let m_retries: Int32;
  private let m_readyDispatched: Bool;   // NCZoning-DataReady fired once (cache load or first 200)

  // The request in flight. Kept because HttpWatch waits on the DelaySystem and a save load drops
  // that wait: OnSessionReady starts a new watch on a call still pending.
  private let m_call: ref<HttpCall>;
  private let m_listener: ref<NCZHttpListener>;

  // "No data" message state. The failure and the HUD coming up can happen in either order, so
  // each side sets its flag and calls TryShowNoDataMessage(); it fires once both hold.
  private let m_hudReady: Bool;
  private let m_pendingReason: String;
  private let m_messageShown: Bool;   // once per launch (this system survives save loads)

  private func OnAttach() -> Void {
    GameInstance.GetCallbackSystem()
      .RegisterCallback(n"Session/Ready", this, n"OnSessionReady")
      .SetLifetime(CallbackLifetime.Forever);
  }

  protected cb func OnSessionReady(event: ref<GameSessionEvent>) -> Void {
    let reqs = GameInstance.GetSystemRequestsHandler();
    if IsDefined(reqs) && reqs.IsPreGame() {
      return;
    }
    this.m_gi = this.GetGameInstance();   // capture on the game thread (safe to reuse off-thread)
    // Before the m_done gate: the status sentences must resolve on every session, not just the
    // one that fetched.
    let loc = NCZLocCache.Get();
    if IsDefined(loc) {
      loc.Bind(this.m_gi);
    }
    if this.m_done {
      if IsDefined(this.m_call) {
        this.WatchCall();                  // a save load dropped the previous watch
      }
      return;                              // already fetched this launch
    }
    this.m_done = true;
    this.m_retries = 0;
    // Offline-first: load the file now (store becomes ready + stale), then revalidate if possible.
    let svc = NCZoningService.Get();
    if IsDefined(svc) && svc.LoadCache() {
      let count = svc.GetLocationCount();
      NCZoningLog(s"loaded \(count) locations from cache (stale until revalidated)");
      NCZoningDataEvent.Dispatch(n"NCZoning-DataReady", svc.GetDataVersion(), count, "");   // reds consumers
      NCZoningApi.NotifyDataReady(count, svc.GetDataVersion(), false);                       // CET Lua consumers
      this.m_readyDispatched = true;
      let reg = NCZInstalledRegistry.Get();
      if IsDefined(reg) { reg.Scan(); }
    }
    this.DoFetch();
  }

  // --- network layer ------------------------------------------------------------------

  // Runs on the game thread (Session/Ready, or a retry). Public so NCZRetry can call it.
  public func DoFetch() -> Void {
    let svc = NCZoningService.Get();
    if !IsDefined(svc) {
      return;
    }
    let refusal = HttpClient.Refusal(NCZ_ApiUrl());
    if StrLen(refusal) > 0 {
      this.NetworkOff(svc, refusal);
      return;
    }
    // No ?full=1. The API serves one representation now, and the parameter is a no-op alias.
    let request = HttpRequest.Get(NCZ_ApiUrl());
    let etag = NCZ_StrongEtag(svc.GetEtag());
    let conditional = StrLen(etag) > 0;
    if conditional {
      request.SetHeader("If-None-Match", etag);   // -> 304 if unchanged
    }
    this.m_call = request.Send();
    this.WatchCall();
    NCZoningLog(s"fetch started (conditional=\(conditional))");
  }

  private func WatchCall() -> Void {
    if !IsDefined(this.m_listener) {
      this.m_listener = new NCZHttpListener();
      this.m_listener.m_fetcher = this;
    }
    HttpWatch.Start(this.m_gi, this.m_call, this.m_listener);
  }

  // RedFunctions.ini does not allow the request. Retrying cannot change that this session, so the
  // session serves what LoadCache read, or reports that it has nothing.
  private func NetworkOff(svc: ref<NCZoningService>, refusal: String) -> Void {
    if svc.IsReady() {
      svc.SetStatusReason(NCZ_REASON_OFFLINE_SNAPSHOT());   // stale until requests are allowed
      NCZoningWarn(s"web requests are off; serving \(svc.GetLocationCount()) cached locations. \(NCZ_TurnOnRequests())");
      return;
    }
    // LoadCache already recorded why (cache_missing / cache_invalid / storage_unavailable).
    NCZoningError(s"web requests are off and there is no usable \(NCZ_LocationsFile()) (\(svc.GetStatusReason())). \(NCZ_TurnOnRequests())");
    this.ReportNoData(svc.GetStatusReason());
  }

  // Called by NCZHttpListener on the game thread once the call is done.
  public func OnHttpDone(call: ref<HttpCall>) -> Void {
    if call != this.m_call {
      return;                              // a watch on a call that has already been handled
    }
    this.m_call = null;

    // A refusal or a transport failure: no answer arrived. Error() is "" when the server answered.
    let error = call.Error();
    if StrLen(error) > 0 {
      NCZoningWarn(s"fetch failed: \(error)");
      this.ScheduleRetry();
      return;
    }
    let status = call.Status();

    // 304: the cached copy is current (store already loaded).
    if status == 304 {
      NCZoningLog("304 Not Modified - cache is current");
      let confirm = new NCZApplyResult();
      confirm.m_notModified = true;
      this.ApplyResult(confirm);
      return;
    }

    if !call.Succeeded() {
      NCZoningWarn(s"fetch failed (status \(status))");
      this.ScheduleRetry();
      return;
    }

    let body = call.Text();
    let root = JsonText.Parse(body);
    let obj = IsDefined(root) ? root.AsMap() : null;
    if !IsDefined(obj) {
      NCZoningWarn(s"response body did not parse as a JSON object: \(JsonText.LastError())");
      this.ScheduleRetry();
      return;
    }
    let dataArr = obj.List("data");
    if !IsDefined(dataArr) {
      NCZoningWarn("response has no data array");
      this.ScheduleRetry();
      return;
    }
    let apply = new NCZApplyResult();
    apply.m_notModified = false;
    apply.m_locations = NCZLocation.FromJsonList(dataArr);
    apply.m_datasetVersion = obj.Text("dataset_version", "");
    apply.m_recencyDays = obj.Int("recently_updated_days", 0);
    apply.m_etag = call.Header("ETag");
    apply.m_body = body;
    NCZoningLog(s"parsed \(ArraySize(apply.m_locations)) locations");
    this.ApplyResult(apply);
  }

  // --- shared -------------------------------------------------------------------------

  // Runs on the game thread. Safe to swap the store and touch state.
  public func ApplyResult(r: ref<NCZApplyResult>) -> Void {
    let svc = NCZoningService.Get();
    if !IsDefined(svc) {
      NCZoningError("apply: NCZoningService missing");
      return;
    }
    if r.m_error {
      // Retries exhausted. Stay quiet if the cache is still serving; otherwise the player has no
      // data and the only fix is a manual download, so say so.
      svc.SetStatusReason(r.m_reason);
      if svc.IsReady() {
        NCZoningDataEvent.Dispatch(n"NCZoning-DataError", svc.GetDataVersion(), svc.GetLocationCount(), r.m_reason);
        NCZoningApi.NotifyDataError(r.m_reason);
        NCZoningWarn(s"DataError dispatched (\(r.m_reason)); still serving \(svc.GetLocationCount()) cached locations");
      } else {
        NCZoningError(s"DataError dispatched (\(r.m_reason)); no data available");
        this.ReportNoData(r.m_reason);
      }
      return;
    }
    if r.m_notModified {
      svc.SetStale(false);                       // cache confirmed current by the server
      svc.SetStatusReason("");
      NCZoningLog("cache confirmed current (304)");
      return;
    }
    // 200: swap the store and persist, then signal Ready (first) or Refreshed (subsequent).
    svc.SetRecencyWindowDays(r.m_recencyDays);
    svc.SetStore(r.m_locations, r.m_datasetVersion, false);
    svc.WriteCache(r.m_body, r.m_etag, r.m_datasetVersion);
    let count = svc.GetLocationCount();
    if this.m_readyDispatched {
      NCZoningDataEvent.Dispatch(n"NCZoning-DataRefreshed", r.m_datasetVersion, count, "");
      NCZoningApi.NotifyDataReady(count, r.m_datasetVersion, true);
      NCZoningLog(s"store refreshed + cache written: \(count) locations, dataset=\(r.m_datasetVersion)");
    } else {
      NCZoningDataEvent.Dispatch(n"NCZoning-DataReady", r.m_datasetVersion, count, "");
      NCZoningApi.NotifyDataReady(count, r.m_datasetVersion, false);
      this.m_readyDispatched = true;
      NCZoningLog(s"store ready + cache written: \(count) locations, dataset=\(r.m_datasetVersion)");
    }
    // After the store swap, in both branches: the cache-load scan tested the records the CACHE
    // held, and this payload can carry records it did not.
    let reg = NCZInstalledRegistry.Get();
    if IsDefined(reg) { reg.Scan(); }
  }

  // No data and no way to get any. Signal consumers, then tell the player on screen - the only
  // channel that reaches someone who is not reading logs.
  private func ReportNoData(reason: String) -> Void {
    NCZoningDataEvent.Dispatch(n"NCZoning-DataError", "", 0, reason);
    NCZoningApi.NotifyDataError(reason);
    this.m_pendingReason = reason;
    this.TryShowNoDataMessage();
  }

  public func OnHudReady() -> Void {
    this.m_hudReady = true;
    this.TryShowNoDataMessage();
  }

  private func TryShowNoDataMessage() -> Void {
    if this.m_messageShown || !this.m_hudReady || StrLen(this.m_pendingReason) == 0 {
      return;
    }
    this.m_messageShown = true;
    let msg = new NCZNoDataMessage();
    msg.m_gi = this.m_gi;
    msg.m_reason = this.m_pendingReason;
    GameInstance.GetDelaySystem(this.m_gi).DelayCallback(msg, 3.0);   // let the HUD intro settle
  }

  private func ScheduleRetry() -> Void {
    if this.m_retries >= 3 {
      // WARN, not ERROR: ApplyResult decides whether this session is actually dead, and logs the
      // ERROR only in the branch where the cache is not serving either.
      NCZoningWarn("fetch giving up after 3 retries");
      let err = new NCZApplyResult();
      err.m_error = true;
      err.m_reason = NCZ_REASON_FETCH_FAILED();
      this.ApplyResult(err);
      return;
    }
    this.m_retries += 1;
    let backoff = Cast<Float>(this.m_retries) * 2.0;   // 2s, 4s, 6s
    NCZoningWarn(s"scheduling retry \(this.m_retries)/3 in \(backoff)s");
    let retry = new NCZRetry();
    retry.m_fetcher = this;
    GameInstance.GetDelaySystem(this.m_gi).DelayCallback(retry, backoff);
  }
}

// One fetch outcome, handed to ApplyResult.
public class NCZApplyResult {
  public let m_notModified: Bool;                     // true for a 304 (no payload)
  public let m_error: Bool;                           // true for a give-up -> dispatch DataError
  public let m_reason: String;
  public let m_locations: array<ref<NCZLocation>>;
  public let m_datasetVersion: String;
  public let m_etag: String;
  public let m_body: String;                          // raw response body, for the cache write
  public let m_recencyDays: Int32;                    // envelope recently_updated_days; 0 = absent
}

// Re-arms a fetch on the game thread after a backoff delay.
public class NCZRetry extends DelayCallback {
  public let m_fetcher: wref<NCZoningFetcher>;

  public func Call() -> Void {
    if IsDefined(this.m_fetcher) {
      this.m_fetcher.DoFetch();
    }
  }
}

// "Loading finished, player is in the world." Must be a hook, not a timer: the WarningMessage
// blackboard slot is dropped unless WarningMessageGameController is already listening on it.
@wrapMethod(QuestTrackerGameController)
protected cb func OnInitialize() -> Bool {
  let result = wrappedMethod();
  let player = this.GetPlayerControlledObject();
  if IsDefined(player) {
    let fetcher = GameInstance.GetScriptableSystemsContainer(player.GetGame())
      .Get(n"NCZoning.Core.NCZoningFetcher") as NCZoningFetcher;
    if IsDefined(fetcher) {
      fetcher.OnHudReady();
    }
  }
  return result;
}

// The red "no location data" alert. WarningMessage is the alert slot that honours `duration`;
// OnscreenMessage is the cinematic-subtitle slot and fades on its own animation.
public class NCZNoDataMessage extends DelayCallback {
  public let m_gi: GameInstance;
  public let m_reason: String;

  public func Call() -> Void {
    // Wording lives in NCZStatusMessage; do not inline the sentences here.
    let text = NCZStatusMessage(this.m_reason);
    if StrLen(text) == 0 {
      return;
    }

    let msg: SimpleScreenMessage;
    msg.isShown = true;
    msg.duration = 8.0;                      // long enough to read three lines
    msg.message = text;
    msg.type = SimpleMessageType.Negative;   // -> Default state = red error styling
    GameInstance.GetBlackboardSystem(this.m_gi)
      .Get(GetAllBlackboardDefs().UI_Notifications)
      .SetVariant(GetAllBlackboardDefs().UI_Notifications.WarningMessage, ToVariant(msg), true);
  }
}
