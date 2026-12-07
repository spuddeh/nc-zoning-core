// ======================================================================================
// Mod Name: NCZoningCore
// File: Api1_3.reds
// Author: Spuddeh
// Description: Version marker for RedRequire: a consumer that needs Core 1.3 imports this
//              module, and a failed compile then names the version it needs. It marks the
//              whole public surface of 1.3.0; a later release that adds API adds its own marker. The function is
//              required because redscript refuses to import an empty module. Never removed.
// Mod Version: 1.3.0
// ======================================================================================

module NCZoning.Api1_3

public func NCZoningApi1_3() -> String { return "NC Zoning Board - Core"; }
