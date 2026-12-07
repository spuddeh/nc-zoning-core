// ======================================================================================
// Mod Name: NCZoningCore
// File: translations/English.reds
// Author: Spuddeh
// Description: The source of truth for every player-facing string - the four status
//              sentences the no-data banner shows and GetStatusMessage() hands to
//              consumers. Codeware's ModLocalizationPackage.
//
//              ADDING A LANGUAGE IS ADDITIVE: copy this file, translate the second
//              argument of every Text() call, extend ModLocalizationPackage under a new
//              name, and add one case to Provider.reds. Never translate the KEY.
//
//              {file} is the registry cache filename (NCZ_LocationsFile), substituted at
//              the call site. Keep the placeholder; never spell the filename out here.
// Mod Version: 1.3.0
// Credits: psiberx (Codeware)
// ======================================================================================

module NCZoning.Translations

import Codeware.Localization.*

public class NCZ_English extends ModLocalizationPackage {
  protected func DefineTexts() -> Void {
    // Usable data that can never refresh. Informational, not an error.
    this.Text("NCZ.statusSnapshot",    "NC Zoning: using a local copy of the location data. It refreshes once web requests to api.nczoning.net are on in RedFunctions.ini - see the mod page.");
    this.Text("NCZ.statusUnreadable",  "NC Zoning: {file} is unreadable. Re-download it - see the mod page.");
    // Fetch failed with the network layer present.
    this.Text("NCZ.statusFetchFailed", "NC Zoning: could not download the location registry, and no local copy exists. See the mod page.");
    // No network layer and no hand-supplied file.
    this.Text("NCZ.statusNoData",      "NC Zoning: no location data. Turn on web requests to api.nczoning.net in RedFunctions.ini, or download {file} by hand - see the mod page.");

    // --- area names ------------------------------------------------------------------
    // ONE KEY, not thirty-six. LocalizeArea names an area from the game's own district record,
    // so every district and subdistrict is already translated wherever the game is. The casino
    // is a registry POI with no district record behind it, so it is the only area name that has
    // to live here.
    //
    // "North Oak", not "North Oaks". The game's own name for the district is LocKey#10967,
    // singular, and it reads that way 47 times against 1 across every string the game ships -
    // the one plural is two characters typing at each other in a shard. Only the TweakDB path is
    // plural (Districts.NorthOaks), and no player sees a TweakDB path.
    this.Text("NCZ.area.northOaksCasino", "North Oak Casino");
  }
}
