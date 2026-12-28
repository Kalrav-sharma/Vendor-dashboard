// Dispatch-facility type, for SLA › Trends › On-Time Delivery by facility.
// Mirrors scripts/sop_common.py (the portal's own definition): WAREHOUSE_FACILITY_CODES are the 5 mother
// warehouses plus Pataudi/Panchla (sub-locations of GGN/KOL), DARK_STORE_FACILITIES the tracked dark
// stores (plus the Mumbai Nerole and Kalyan stores Kalrav confirmed as darkstores, which sop_common.py
// does not track), and the PB-UC-SFX-* facilities are the SFX MFCs. Keep this in step with that file. Anything else
// (a new dark store not tracked there, PB-UC-COBLR, or UNASSIGNED = no facility recorded) lands in "other"
// so it is visible rather than silently folded into a real group.
const WAREHOUSES = new Set([
  "PB-UC-BLR", "PB-UC-GGN", "PB-UC-GGN-PATAUDI", "PB-UC-HYD", "PB-UC-BOMBAY", "PB-UC-KOL", "PB-UC-KOL-PANCHLA",
]);
const DARK_STORES = new Set([
  "PB-UC-BLR-NERALURU", "PB-UC-BLR-WHITEFIELD", "PB-UC-BLR-YELAHANKA", "PB-UC-BLR-BUMMANAHALLI", "PB-UC-BLR-CHAMRAJPET",
  "PB-UC-DEL-KAPASHERA", "PB-UC-DEL-OKHLA", "PB-UC-DEL-ROHINI", "PB-UC-DEL-SHAHDARA",
  "PB-UC-KOL-AGARPARA", "PB-UC-KOL-CAMACSTREET", "PB-UC-KOL-TARATALA", "PB-UC-KOL-RAJARHAT",
  "PB-UC-BOM-SION", "PB-UC-BOM-MARINE-LINE", "PB-UC-BOM-POWAI", "PB-UC-BOM-MALAD-WEST", "PB-UC-BOM-MALAD-EAST",
  "PB-UC-BOM-NEROLE", "PB-UC-BOM-KALYAN", // added here 2026-12-17 per Kalrav; not in sop_common.py's tracked list
  "PB-UC-HYD-MANIKONDA",
  "PB-UC-HYD-GREENPARK", "PB-UC-HYD-RAMANAGAR", "PB-UC-HYD-HAFEEZPET", "PB-UC-HYD-BALANAGAR", // added 2026-12-26 per Kalrav
]);

export const FACILITY_TYPES = [
  { id: "warehouse", label: "Primary warehouses" },
  { id: "darkstore", label: "Darkstores" },
  { id: "mfc", label: "MFCs" },
  { id: "other", label: "Other / not mapped" },
];

export function facilityType(code) {
  if (WAREHOUSES.has(code)) return "warehouse";
  if (DARK_STORES.has(code)) return "darkstore";
  if (/^PB-UC-SFX-/.test(code)) return "mfc";
  return "other";
}
