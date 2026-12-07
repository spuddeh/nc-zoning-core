// ======================================================================================
// Mod Name: NCZoningCore
// File: NCZoningService.reds
// Author: Spuddeh
// Description: NCZoningService - the internal ScriptableService that owns the
//              mod's storage folder and the in-memory registry store. NCZoning.Api
//              forwards to this singleton; consumers never import NCZoning.Core.
// Mod Version: 1.3.0
// Credits: psiberx (Codeware), DigitalVixen (RedFunctions)
// ======================================================================================

module NCZoning.Core

import NCZoning.Data.*
import RedFunctions.Storage.*
import RedFunctions.Json.*
import RedLogger.*
import RedFunctions.*

// The log wrapper, and it SHIPS. RedLogger is a hard dependency (a bare import of an absent
// module does not compile). Lines land in r6/logs/mods/NCZoningCore__<date_time>.log, one file
// per session with five kept.
//
// Safe to ship where Log/LogChannel are not: redscript compiles every installed mod into ONE
// unit, so the `native func` declaration a Logs.reds carries is global, and two mods each
// shipping one is a duplicate declaration that breaks every redscript mod on the machine.
// RedLogger's signature ships once, inside the plugin, so callers cannot collide. Logs.reds is
// still never shipped.
//
// The level goes through RedLog.AppendLevel, which writes it as a tag RedLogger owns, and is set
// at the wrapper rather than at a call site so it cannot be typed wrong. An unrecognised level
// string normalises to INFO, so a typo could only ever downgrade a line, never drop it.
//
// REQUIRES REDLOGGER 1.2.0+, where AppendLevel arrives. The stated floor is 1.3.0 because RCF
// 2.1.0 needs that much, so this adds no new requirement - but the tag is not dressing, it is the
// call an older RedLogger cannot resolve.
//
// RCF 2.1.0 colours on the tag and its SHOWING filter selects on it, so the level decides whether
// a line is findable in the in-game viewer. Pick it at the call site accordingly:
//   Log   - the mod is working, and a player would recognise what happened
//   Warn  - degraded but still serving: stale data, a soft dependency absent, a retry pending
//   Error - this session cannot do the thing at all
public func NCZoningLog(value: script_ref<String>) -> Void {
  RedLog.AppendLevel("NCZoningCore", "INFO", s"\(value)");
}

public func NCZoningWarn(value: script_ref<String>) -> Void {
  RedLog.AppendLevel("NCZoningCore", "WARN", s"\(value)");
}

public func NCZoningError(value: script_ref<String>) -> Void {
  RedLog.AppendLevel("NCZoningCore", "ERROR", s"\(value)");
}

// The registry cache filename, in ONE place. It is part of the user-facing contract - players
// download it by hand when they keep web requests off - so it also appears in the README, the
// Nexus description and the curl command. It lives in r6\storages\NCZoningCore\.
//
// Renamed from `locations_full.json` before 1.0.0 shipped, while there was no installed base to
// break; the `_full` recorded the API's old slim/full split, which no longer exists. AFTER
// 1.0.0 a change here needs a migration read of the old name, not a rename.
public func NCZ_LocationsFile() -> String { return "locations.json"; }

// Values for GetStatusReason(); "" means live data. Public contract, like the event names:
// consumers compare against these, so additive only, never rename.
public func NCZ_REASON_OFFLINE_SNAPSHOT() -> String { return "offline_snapshot"; }   // web requests off; cached or hand-supplied file, usable but stale
public func NCZ_REASON_CACHE_MISSING() -> String { return "cache_missing"; }         // no locations.json
public func NCZ_REASON_CACHE_INVALID() -> String { return "cache_invalid"; }         // present but empty / unparseable
public func NCZ_REASON_STORAGE_UNAVAIL() -> String { return "storage_unavailable"; } // ModStorage.Open returned null
public func NCZ_REASON_FETCH_FAILED() -> String { return "fetch_failed"; }           // retries exhausted; cache may still serve

// The player-facing sentence for a status reason; "" when live. Surfaced to consumers as
// NCZoning.Api.GetStatusMessage(). The only copy of this wording - the core's no-data banner
// reads it too - so do not restate these sentences anywhere else. The sentences themselves
// live in translations/English.reds; this resolves the key for the game's language.
public func NCZStatusMessage(reason: String) -> String {
  if StrLen(reason) == 0 {
    return "";                                       // live
  }
  // Usable data that can never refresh. Informational, not an error - IsReady() is true.
  if UnicodeStringEqual(reason, NCZ_REASON_OFFLINE_SNAPSHOT()) {
    return NCZ_T("NCZ.statusSnapshot");
  }
  if UnicodeStringEqual(reason, NCZ_REASON_CACHE_INVALID()) {
    return NCZ_T1("NCZ.statusUnreadable", "{file}", NCZ_LocationsFile());
  }
  if NCZHttpAvailable() {
    return NCZ_T("NCZ.statusFetchFailed");
  }
  return NCZ_T1("NCZ.statusNoData", "{file}", NCZ_LocationsFile());
}

public class NCZoningService extends ScriptableService {
  private let m_storage: ref<ModStorage>;
  private let m_locations: array<ref<NCZLocation>>;
  private let m_ready: Bool;
  private let m_stale: Bool;
  private let m_datasetVersion: String;
  private let m_etag: String;                 // last ETag (verbatim, incl. quotes + -full)
  private let m_statusReason: String;         // "" once live data is in hand; see NCZ_REASON_* above
  // The recency window, in days, from the response envelope. Defaults to 7 so a payload that
  // omits it still answers; the API is what owns the real number.
  private let m_recencyDays: Int32 = 7;

  // --- lifecycle ---------------------------------------------------------------

  private cb func OnLoad() -> Void {
    // r6\storages\NCZoningCore\. The fetch + Session/Ready lifecycle live in NCZoningFetcher
    // (a ScriptableSystem, so it has GetGameInstance() for DelaySystem, which a
    // ScriptableService lacks).
    this.m_storage = ModStorage.Open("NCZoningCore");
    if !IsDefined(this.m_storage) {
      NCZoningError(s"storage unavailable: \(ModStorage.LastError())");
    }
    NCZoningDataEvent.RegisterNames();   // declare the public event names before anyone subscribes
  }

  public static func Get() -> ref<NCZoningService> {
    return GameInstance.GetScriptableServiceContainer()
      .GetService(n"NCZoning.Core.NCZoningService") as NCZoningService;
  }

  public func GetStorage() -> ref<ModStorage> {
    return this.m_storage;
  }

  // --- status ------------------------------------------------------------------

  public func IsReady() -> Bool { return this.m_ready; }
  public func IsStale() -> Bool { return this.m_stale; }
  public func GetDataVersion() -> String { return this.m_datasetVersion; }
  public func GetEtag() -> String { return this.m_etag; }
  public func SetStale(stale: Bool) -> Void { this.m_stale = stale; }
  public func GetStatusReason() -> String { return this.m_statusReason; }
  public func SetStatusReason(reason: String) -> Void { this.m_statusReason = reason; }
  // Inline-safe count (field-internal ArraySize). Callers can use this instead of
  // ArraySize(GetAllLocations()) which would hit the rvalue-array bug.
  public func GetLocationCount() -> Int32 { return ArraySize(this.m_locations); }

  // --- offline cache -----------------------------------------------------------

  // Offline-first: parse the cached body into the store and load the ETag. Marks the store
  // ready but STALE (cache is unverified until the network confirms via 200/304). Returns
  // true if a usable cache was loaded. Runs on the game thread (called from Session/Ready).
  public func LoadCache() -> Bool {
    // Each early return records a reason, so the failure the player sees separates "never
    // downloaded" from "downloaded but broken".
    if !IsDefined(this.m_storage) {
      this.m_statusReason = NCZ_REASON_STORAGE_UNAVAIL();
      return false;
    }
    if !this.m_storage.Has(NCZ_LocationsFile()) {
      this.m_statusReason = NCZ_REASON_CACHE_MISSING();
      return false;
    }
    let body = this.m_storage.ReadText(NCZ_LocationsFile());
    if StrLen(body) == 0 {
      this.m_statusReason = NCZ_REASON_CACHE_INVALID();
      return false;
    }
    let root = JsonText.Parse(body);
    let obj = IsDefined(root) ? root.AsMap() : null;
    if !IsDefined(obj) {
      this.m_statusReason = NCZ_REASON_CACHE_INVALID();
      return false;
    }
    let dataArr = obj.List("data");
    if !IsDefined(dataArr) {
      this.m_statusReason = NCZ_REASON_CACHE_INVALID();
      return false;
    }
    this.SetRecencyWindowDays(obj.Int("recently_updated_days", 0));
    this.SetStore(NCZLocation.FromJsonList(dataArr), obj.Text("dataset_version", ""), true);   // stale until revalidated

    // Load the stored ETag (meta.json) so the next fetch can send If-None-Match.
    this.m_etag = "";
    let meta = this.m_storage.ReadJson("meta.json");
    let metaObj = IsDefined(meta) ? meta.AsMap() : null;
    if IsDefined(metaObj) {
      this.m_etag = metaObj.Text("etag", "");
    }
    return true;
  }

  // Persist a fresh (200) payload + its ETag. Called on the game thread.
  // This is a synchronous write of ~216 KB, and it lands during the load screen.
  public func WriteCache(body: String, etag: String, datasetVersion: String) -> Void {
    if !IsDefined(this.m_storage) {
      return;
    }
    if !this.m_storage.WriteText(NCZ_LocationsFile(), body) {
      NCZoningWarn(s"could not write \(NCZ_LocationsFile()): \(ModStorage.LastError())");
    }
    let meta = JsonMap.Make();
    meta.PutText("etag", etag);
    meta.PutText("dataset_version", datasetVersion);
    this.m_storage.WriteJson("meta.json", meta);
    this.m_etag = etag;
  }

  // Swap the live store. Called ON THE GAME THREAD once a fetch or cache load produces new
  // data, so the read side (Api/queries) stays race-free.
  public func SetStore(locations: array<ref<NCZLocation>>, datasetVersion: String, stale: Bool) -> Void {
    this.m_locations = locations;
    this.m_datasetVersion = datasetVersion;
    this.m_stale = stale;
    this.m_ready = true;
    this.m_statusReason = "";   // caller re-stamps an informational reason if one still applies
    this.RecomputeRecency();
  }

  // --- recency -----------------------------------------------------------------

  public func GetRecencyWindowDays() -> Int32 {
    return this.m_recencyDays;
  }

  // Set from the envelope's recently_updated_days BEFORE SetStore, so the recompute uses this
  // payload's window rather than the last one's. A missing or nonsense value keeps the default.
  public func SetRecencyWindowDays(days: Int32) -> Void {
    if days > 0 {
      this.m_recencyDays = days;
    }
  }

  // Answer "was this updated recently" against the clock, for the store just swapped in.
  //
  // THIS IS THE ONLY PLACE THE ANSWER COMES FROM. The API served the same bool until surface
  // 0.6.0 and no longer does, which changes nothing here: a bool is computed when the payload is
  // BUILT, and an offline-first cache can be read a fortnight later, so it would go on claiming a
  // mod was updated recently long after it stopped being true. `updated_at` does not go stale, and
  // RedFunctions supplies the clock.
  //
  // TWO CASES ANSWER "no" AND MEAN "cannot say": a record with no usable date (epoch 0.0), and a
  // clock that answers nothing. Neither can be improved on locally, and claiming nothing is the
  // honest reading - a badge drawn from a guess is worse than no badge.
  private func RecomputeRecency() -> Void {
    let now = RedFunc.RealTimestamp();
    if now <= 0.0d {
      NCZoningWarn("no wall clock; nothing reads as recently updated this session");
      return;
    }
    let cutoff = now - Cast<Double>(this.m_recencyDays) * 86400.0d;
    let recent = 0;
    let undated = 0;
    let i = 0;
    let total = ArraySize(this.m_locations);
    while i < total {
      let stamp = this.m_locations[i].UpdatedAtEpoch();
      if stamp > 0.0d {
        let isRecent = stamp > cutoff;
        if isRecent {
          recent += 1;
        }
        this.m_locations[i].SetRecentlyUpdated(isRecent);
      } else {
        undated += 1;
      }
      i += 1;
    }
    // Counts what the answer IS, not how many records disagree with anything. There is no served
    // bool to compare against, so a difference count restates the recent count while reading like
    // a fault.
    NCZoningLog(s"recency: window=\(this.m_recencyDays)d, \(recent) of \(total) recent, \(undated) undated");
  }

  // --- location queries (pure; operate on the in-memory store) -----------------

  public func GetAllLocations() -> array<ref<NCZLocation>> {
    return this.m_locations;
  }

  public func GetLocationById(id: String) -> ref<NCZLocation> {
    let i = 0;
    while i < ArraySize(this.m_locations) {
      if UnicodeStringEqual(this.m_locations[i].Id(), id) {
        return this.m_locations[i];
      }
      i += 1;
    }
    return null;
  }

  public func GetLocationsByCategory(category: String) -> array<ref<NCZLocation>> {
    let out: array<ref<NCZLocation>>;
    let i = 0;
    while i < ArraySize(this.m_locations) {
      if UnicodeStringEqual(this.m_locations[i].Category(), category) {
        ArrayPush(out, this.m_locations[i]);
      }
      i += 1;
    }
    return out;
  }

  public func GetLocationsByTag(tag: String) -> array<ref<NCZLocation>> {
    let out: array<ref<NCZLocation>>;
    let i = 0;
    while i < ArraySize(this.m_locations) {
      // Bind Tags() to a local FIRST: ArrayContains on an inline array-return reads garbage
      // in redscript (rvalue-array bug).
      let tags = this.m_locations[i].Tags();
      if ArrayContains(tags, tag) {
        ArrayPush(out, this.m_locations[i]);
      }
      i += 1;
    }
    return out;
  }

  // Registry locations whose server-computed district matches (e.g. "Watson"). The consumer
  // supplies the district in API vocabulary; joining that to the player's live district is the
  // consumer's job (game DistrictManager + a normalization map).
  public func GetLocationsByDistrict(district: String) -> array<ref<NCZLocation>> {
    let out: array<ref<NCZLocation>>;
    let i = 0;
    while i < ArraySize(this.m_locations) {
      if UnicodeStringEqual(this.m_locations[i].District(), district) {
        ArrayPush(out, this.m_locations[i]);
      }
      i += 1;
    }
    return out;
  }

  public func GetLocationsBySubdistrict(subdistrict: String) -> array<ref<NCZLocation>> {
    let out: array<ref<NCZLocation>>;
    let i = 0;
    while i < ArraySize(this.m_locations) {
      if UnicodeStringEqual(this.m_locations[i].Subdistrict(), subdistrict) {
        ArrayPush(out, this.m_locations[i]);
      }
      i += 1;
    }
    return out;
  }

  // Linear scan over ~300 entries (squared distance, no sqrt). Compares the full
  // 3D CET position against pos within radius.
  public func GetLocationsNear(pos: Vector4, radius: Float) -> array<ref<NCZLocation>> {
    let out: array<ref<NCZLocation>>;
    let r2 = radius * radius;
    let i = 0;
    while i < ArraySize(this.m_locations) {
      let p = this.m_locations[i].Pos();
      let dx = p.X - pos.X;
      let dy = p.Y - pos.Y;
      let dz = p.Z - pos.Z;
      if (dx * dx + dy * dy + dz * dz) <= r2 {
        ArrayPush(out, this.m_locations[i]);
      }
      i += 1;
    }
    return out;
  }
}
