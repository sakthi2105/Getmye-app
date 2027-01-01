const DeliveryPerson = require('../models/DeliveryPerson');
const LiveLocation = require('../models/LiveLocation');
const Order = require('../models/Order');
const WaitingCustomer = require('../models/WaitingCustomer');
const Notification = require('../models/Notification');
const { getNextSequence } = require('../models/Counter');
const { isTesterPhone, isTesterCustomer, isPublicStoreOnline } = require('../utils/testerWhitelist');
const { buildPartnerIdVariants } = require('../utils/idVariants');

// Kumbakonam Mahamaham Kulam (Tank) Center Definition
const MAHAMAHAM_KULAM_CENTER = {
  latitude: 10.9585,
  longitude: 79.3820,
  name: "Kumbakonam Mahamaham Kulam Center"
};

// Kumbakonam Geofence Definition (5 km radius centered on Mahamaham Tank)
const KUMBAKONAM_GEOFENCE = {
  center: {
    latitude: MAHAMAHAM_KULAM_CENTER.latitude,
    longitude: MAHAMAHAM_KULAM_CENTER.longitude
  },
  maxRadiusKm: 5.0, // 5 km — Service availability & dispatch boundary centered at Mahamaham Tank
  errorMessage: "Sorry, our service is currently unavailable in your location. We’re planning to expand to your area in the future. Thank you for your patience and understanding!"
};

// Progressive Ring Dispatch — Expanding radius rings (500m → 1km → 2km → 3.5km → 5km)
const DISPATCH_RINGS_KM = [0.5, 1.0, 2.0, 3.5, 5.0];

// Welcome Offer Dispatch Rings — First 500m (0.5km), then 1km (1.0km), then 2km (2.0km), plus town boundaries
const WELCOME_OFFER_RINGS_KM = [0.5, 1.0, 2.0, 3.5, 5.0];

// Calculate Haversine distance in kilometers between two GPS coordinates
function calculateDistanceKm(lat1, lon1, lat2, lon2) {
  if (lat1 == null || lon1 == null || lat2 == null || lon2 == null) return Infinity;
  const numLat1 = Number(lat1);
  const numLon1 = Number(lon1);
  const numLat2 = Number(lat2);
  const numLon2 = Number(lon2);
  if (isNaN(numLat1) || isNaN(numLon1) || isNaN(numLat2) || isNaN(numLon2)) return Infinity;

  const R = 6371; // Earth's radius in km
  const dLat = (numLat2 - numLat1) * Math.PI / 180;
  const dLon = (numLon2 - numLon1) * Math.PI / 180;
  const a =
    Math.sin(dLat / 2) * Math.sin(dLat / 2) +
    Math.cos(numLat1 * Math.PI / 180) * Math.cos(numLat2 * Math.PI / 180) *
    Math.sin(dLon / 2) * Math.sin(dLon / 2);
  const c = 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
  return Number((R * c).toFixed(2));
}

// Strict location-based check for Kumbakonam town
function isWithinKumbakonam(latitude, longitude) {
  if (latitude == null || longitude == null) return false;
  const numLat = Number(latitude);
  const numLng = Number(longitude);
  if (isNaN(numLat) || isNaN(numLng)) return false;

  const distance = calculateDistanceKm(
    numLat,
    numLng,
    KUMBAKONAM_GEOFENCE.center.latitude,
    KUMBAKONAM_GEOFENCE.center.longitude
  );

  return distance <= KUMBAKONAM_GEOFENCE.maxRadiusKm;
}

// Normalize and match partner IDs (e.g. dp_001 vs DP001 vs dp_1, dp_0 vs DP000)
function partnerIdsMatch(id1, id2) {
  if (!id1 || !id2) return false;
  const s1 = id1.toString().trim().toLowerCase();
  const s2 = id2.toString().trim().toLowerCase();
  if (s1 === s2) return true;
  const d1 = s1.replace(/[^0-9]/g, '');
  const d2 = s2.replace(/[^0-9]/g, '');
  if (d1.length > 0 && d2.length > 0) {
    const n1 = d1.replace(/^0+/, '') || '0';
    const n2 = d2.replace(/^0+/, '') || '0';
    return n1 === n2;
  }
  return false;
}

// Check if a partner ID exists in a list of partner IDs
function isPartnerInList(partnerId, list = []) {
  if (!partnerId || !Array.isArray(list)) return false;
  return list.some(item => partnerIdsMatch(partnerId, item));
}

/**
 * Helper to get a canonical clean identifier for a partner ID (lowercased without non-digits / leading zeros).
 * Preserves '0' for IDs like 'dp_0' / 'DP000' so they match consistently across services.
 */
function toCanonicalId(id) {
  if (!id) return '';
  const s = id.toString().trim().toLowerCase();
  const digits = s.replace(/[^0-9]/g, '');
  if (digits.length > 0) {
    const stripped = digits.replace(/^0+/, '');
    return stripped.length > 0 ? stripped : '0';
  }
  return s;
}

/**
 * Shared helper that computes genuinely ONLINE partners and classifies each into:
 * - free: 0 active orders (all prior orders completed/cancelled) & no unexpired pending offer
 * - preBill: 1 active order before Send Bill ('accepted' / 'purchasing_food' & !bill_confirmed) & no queued order
 * - busy: sent bill ('bill_sent', 'picked_up', 'in_transit', bill_confirmed) OR 2+ / queued orders OR unexpired pending offer
 *
 * Online rule:
 * - DeliveryPerson.dp_status === 'online'
 * - LiveLocation.is_online === true
 * - LiveLocation.last_updated within LIVE_HEARTBEAT_WINDOW_MS (45s), refreshed by login/status toggle,
 *   foreground app polling, and background DeliveryOrderForegroundService (keeps UI-closed online partners active,
 *   while automatically excluding old/registered accounts and killed/inactive partner apps).
 */
const MAX_ACTIVE_ORDERS_PER_PARTNER = 3;
const BATCH_ACCEPT_COOLDOWN_MS = 60 * 1000;
const LIVE_HEARTBEAT_WINDOW_MS = 45 * 1000;
const PARTNER_RESERVATION_TTL_MS = 10 * 1000;

function getStartOfTodayIstUtc() {
  const istOffsetMs = (5 * 60 + 30) * 60 * 1000;
  const nowIst = new Date(Date.now() + istOffsetMs);
  const startOfIstDayMs = Date.UTC(
    nowIst.getUTCFullYear(),
    nowIst.getUTCMonth(),
    nowIst.getUTCDate()
  );
  return new Date(startOfIstDayMs - istOffsetMs);
}

function buildCustomerNotifRecipientVariants(userId, phone) {
  const variants = new Set();
  for (const raw of [userId, phone]) {
    const s = (raw || '').toString().trim();
    if (!s) continue;
    variants.add(s);
    const digits = s.replace(/\D/g, '');
    if (digits.length >= 10) {
      const ten = digits.slice(-10);
      variants.add(digits);
      variants.add(ten);
      variants.add(`+91${ten}`);
      variants.add(`91${ten}`);
    }
  }
  return Array.from(variants);
}

// In-flight reservation map prevents concurrent order creates/reassignments
// from assigning the same partner before MongoDB save completes.
const reservedPartnerOffers = new Map();

function pruneExpiredReservations(nowMs = Date.now()) {
  for (const [key, entry] of reservedPartnerOffers.entries()) {
    if (!entry || nowMs >= entry.expiresAtMs) {
      reservedPartnerOffers.delete(key);
    }
  }
}

function tryReservePartnerOffer(partnerId, orderId, ttlMs = PARTNER_RESERVATION_TTL_MS) {
  const key = toCanonicalId(partnerId);
  if (!key) return true;
  const nowMs = Date.now();
  pruneExpiredReservations(nowMs);
  const existing = reservedPartnerOffers.get(key);
  if (existing && existing.orderId !== orderId && nowMs < existing.expiresAtMs) {
    return false;
  }
  reservedPartnerOffers.set(key, {
    orderId: orderId || '',
    expiresAtMs: nowMs + ttlMs
  });
  return true;
}

function releasePartnerReservation(partnerId, orderId = null) {
  const key = toCanonicalId(partnerId);
  if (!key) return;
  const existing = reservedPartnerOffers.get(key);
  if (!existing) return;
  if (!orderId || !existing.orderId || existing.orderId === orderId) {
    reservedPartnerOffers.delete(key);
  }
}

async function getOnlinePartnerState(excludeOrderId = null, { onlyTesterPartners = false } = {}) {
  const rawOnlineDPs = await DeliveryPerson.find({
    dp_status: 'online'
  }).select('DP_id name mobile_number dp_status').lean();

  const onlineDPs = onlyTesterPartners
    ? (rawOnlineDPs || []).filter(dp => isTesterPhone(dp.mobile_number))
    : (rawOnlineDPs || []);

  if (!onlineDPs || onlineDPs.length === 0) {
    return {
      onlinePartners: [],
      liveLocMap: new Map(),
      freeIds: new Set(),
      preBillIds: new Set(),
      busyIds: new Set()
    };
  }

  const nowMs = Date.now();
  const heartbeatCutoff = new Date(nowMs - LIVE_HEARTBEAT_WINDOW_MS);
  const candidateIdSet = new Set();
  for (const dp of onlineDPs) {
    const rawId = (dp.DP_id || '').toString().trim();
    if (rawId) {
      candidateIdSet.add(rawId);
      candidateIdSet.add(rawId.toLowerCase());
      candidateIdSet.add(rawId.toUpperCase());
      const canon = toCanonicalId(rawId);
      if (canon) candidateIdSet.add(canon);
    }
    const mobile = (dp.mobile_number || '').toString().trim();
    if (mobile) candidateIdSet.add(mobile);
  }
  const candidatePartnerIds = Array.from(candidateIdSet);

  const pendingQuery = {
    status: 'pending',
    current_assigned_partner_id: { $ne: null },
    assignment_expires_at: { $gt: new Date() }
  };
  if (excludeOrderId) {
    pendingQuery.order_id = { $ne: excludeOrderId };
  }

  const [allLiveLocs, activeOrders, pendingOrders] = await Promise.all([
    LiveLocation.find({
      $or: [
        { is_online: true, last_updated: { $gte: heartbeatCutoff } },
        { is_online: false, partner_id: { $in: candidatePartnerIds } }
      ]
    }).select('partner_id is_online latitude longitude last_updated').lean(),
    Order.find({
      status: { $in: ['accepted', 'purchasing_food', 'bill_sent', 'picked_up', 'in_transit', 'queued_accepted'] }
    }).select('partner_id status bill_confirmed accepted_at created_at').lean(),
    Order.find(pendingQuery).select('current_assigned_partner_id').lean()
  ]);

  const offlinePartnerKeys = new Set();
  const liveLocMap = new Map();
  for (const loc of allLiveLocs) {
    if (!loc.partner_id) continue;
    const idLower = loc.partner_id.toString().trim().toLowerCase();
    const canon = toCanonicalId(loc.partner_id);
    if (loc.is_online === false) {
      offlinePartnerKeys.add(idLower);
      if (canon) offlinePartnerKeys.add(canon);
    } else if (loc.is_online === true) {
      const existing = liveLocMap.get(canon || idLower);
      const existingTs = existing && existing.last_updated ? new Date(existing.last_updated).getTime() : 0;
      const curTs = loc.last_updated ? new Date(loc.last_updated).getTime() : 0;
      if (!existing || curTs >= existingTs) {
        liveLocMap.set(idLower, loc);
        if (canon) liveLocMap.set(canon, loc);
      }
    }
  }

  const onlinePartnersMap = new Map();
  for (const dp of onlineDPs) {
    const dpId = (dp.DP_id || '').toString().trim();
    if (!dpId) continue;
    const idLower = dpId.toLowerCase();
    const canon = toCanonicalId(dpId);
    const mobileLower = (dp.mobile_number || '').toString().trim().toLowerCase();
    if (
      offlinePartnerKeys.has(idLower) ||
      (canon && offlinePartnerKeys.has(canon)) ||
      (mobileLower && offlinePartnerKeys.has(mobileLower))
    ) {
      continue;
    }
    const loc =
      liveLocMap.get(canon) ||
      liveLocMap.get(idLower) ||
      (mobileLower ? liveLocMap.get(mobileLower) : null);
    const lastHeartbeatMs = loc && loc.last_updated ? new Date(loc.last_updated).getTime() : 0;
    const isLiveActiveNow = Boolean(loc && loc.is_online === true && (nowMs - lastHeartbeatMs) <= LIVE_HEARTBEAT_WINDOW_MS);
    if (!isLiveActiveNow) {
      continue;
    }
    const key = canon || idLower;
    if (!onlinePartnersMap.has(key)) {
      onlinePartnersMap.set(key, dp);
    }
  }

  const onlinePartners = Array.from(onlinePartnersMap.values());

  const partnerActiveOrdersMap = new Map();
  for (const o of activeOrders) {
    if (!o.partner_id) continue;
    const idLower = o.partner_id.toString().trim().toLowerCase();
    const canon = toCanonicalId(o.partner_id);
    const list = partnerActiveOrdersMap.get(canon || idLower) || [];
    list.push(o);
    partnerActiveOrdersMap.set(idLower, list);
    if (canon) partnerActiveOrdersMap.set(canon, list);
  }

  const pendingOfferKeys = new Set();
  for (const o of pendingOrders) {
    if (!o.current_assigned_partner_id) continue;
    pendingOfferKeys.add(o.current_assigned_partner_id.toString().trim().toLowerCase());
    const canon = toCanonicalId(o.current_assigned_partner_id);
    if (canon) pendingOfferKeys.add(canon);
  }

  // Include active in-flight reservations from concurrent requests
  pruneExpiredReservations(nowMs);
  for (const [resKey, entry] of reservedPartnerOffers.entries()) {
    if (entry && (!excludeOrderId || entry.orderId !== excludeOrderId)) {
      pendingOfferKeys.add(resKey);
    }
  }

  const freeIds = new Set();
  const preBillIds = new Set();
  const busyIds = new Set();

  for (const dp of onlinePartners) {
    const dpIdLower = dp.DP_id.toString().trim().toLowerCase();
    const canon = toCanonicalId(dp.DP_id);
    const mobileLower = (dp.mobile_number || '').toString().trim().toLowerCase();
    const mobileCanon = mobileLower ? toCanonicalId(mobileLower) : '';
    const key = canon || dpIdLower;

    if (
      pendingOfferKeys.has(dpIdLower) ||
      (canon && pendingOfferKeys.has(canon)) ||
      (mobileLower && pendingOfferKeys.has(mobileLower)) ||
      (mobileCanon && pendingOfferKeys.has(mobileCanon))
    ) {
      busyIds.add(key);
      continue;
    }

    const orderMapSeen = new Set();
    const orders = [];
    for (const lookupKey of [canon, dpIdLower, mobileCanon, mobileLower]) {
      if (!lookupKey) continue;
      const found = partnerActiveOrdersMap.get(lookupKey);
      if (!found) continue;
      for (const ord of found) {
        if (!orderMapSeen.has(ord)) {
          orderMapSeen.add(ord);
          orders.push(ord);
        }
      }
    }
    if (orders.length === 0) {
      freeIds.add(key);
      continue;
    }

    const hasLateStage = orders.some(
      o => ['bill_sent', 'picked_up', 'in_transit'].includes(o.status) || o.bill_confirmed === true
    );
    const primaryOrders = orders.filter(o => o.status !== 'queued_accepted');
    const primaryPreBill =
      primaryOrders.length === 1 &&
      ['accepted', 'purchasing_food'].includes(primaryOrders[0].status) &&
      primaryOrders[0].bill_confirmed !== true;

    const lastAcceptedMs = orders.reduce((maxMs, o) => {
      const ts = o.accepted_at
        ? new Date(o.accepted_at).getTime()
        : (o.created_at ? new Date(o.created_at).getTime() : 0);
      return ts > maxMs ? ts : maxMs;
    }, 0);
    const inAcceptCooldown =
      orders.length > 0 &&
      orders.length < MAX_ACTIVE_ORDERS_PER_PARTNER &&
      lastAcceptedMs > 0 &&
      (nowMs - lastAcceptedMs) < BATCH_ACCEPT_COOLDOWN_MS;

    if (orders.length >= MAX_ACTIVE_ORDERS_PER_PARTNER || hasLateStage || inAcceptCooldown) {
      busyIds.add(key);
    } else if (primaryPreBill && orders.length < MAX_ACTIVE_ORDERS_PER_PARTNER) {
      preBillIds.add(key);
    } else {
      busyIds.add(key);
    }
  }

  return { onlinePartners, liveLocMap, freeIds, preBillIds, busyIds };
}

function computeStatsFromState(state, extraBusyPartnerId = null) {
  const { onlinePartners, freeIds, preBillIds, busyIds } = state;
  const extraKey = extraBusyPartnerId ? toCanonicalId(extraBusyPartnerId) : '';
  const extraNewlyBusy =
    extraKey && !busyIds.has(extraKey) && (freeIds.has(extraKey) || preBillIds.has(extraKey));

  const totalOnline = onlinePartners.length;
  const strictlyFreeCount = Math.max(0, freeIds.size - (extraNewlyBusy && freeIds.has(extraKey) ? 1 : 0));
  const preBillCount = Math.max(0, preBillIds.size - (extraNewlyBusy && preBillIds.has(extraKey) ? 1 : 0));
  const availableCount = strictlyFreeCount + preBillCount;
  const busyCount = busyIds.size + (extraNewlyBusy ? 1 : 0);
  const zeroOnline = totalOnline === 0;
  const allBusy = totalOnline > 0 && availableCount === 0;

  return {
    total_online: totalOnline,
    busy_count: busyCount,
    free_count: availableCount,
    strictly_free_count: strictlyFreeCount,
    pre_bill_count: preBillCount,
    available_count: availableCount,
    zero_online: zeroOnline,
    all_busy: allBusy
  };
}

function rankAvailablePartnersFromState(state, customerLat, customerLng, excludedPartnerIds = [], customRings = null) {
  const {
    onlinePartners,
    liveLocMap,
    preBillIds,
    busyIds
  } = state;

  if (!onlinePartners || onlinePartners.length === 0) {
    return [];
  }

  // Candidate matching and distance calculation
  const activeCandidates = [];
  const fallbackCandidates = [];
  const batchCandidates = []; // Pre-bill candidates eligible for stacked / 2nd order
  const now = Date.now();
  const LOCATION_ACTIVE_WINDOW_MS = 5 * 60 * 1000;

  const custLat = (customerLat != null && !isNaN(Number(customerLat))) ? Number(customerLat) : KUMBAKONAM_GEOFENCE.center.latitude;
  const custLng = (customerLng != null && !isNaN(Number(customerLng))) ? Number(customerLng) : KUMBAKONAM_GEOFENCE.center.longitude;

  for (const dp of onlinePartners) {
    const dpId = dp.DP_id.toString().trim();
    const dpIdLower = dpId.toLowerCase();
    const canonId = toCanonicalId(dpId);
    const key = canonId || dpIdLower;

    if (busyIds.has(key)) {
      continue;
    }

    // Check if excluded (declined or timed out for this order)
    if (isPartnerInList(dpId, excludedPartnerIds)) {
      continue;
    }

    const loc = liveLocMap.get(dpIdLower) || (canonId ? liveLocMap.get(canonId) : null);

    // Determine partner coordinates (from LiveLocation if valid, otherwise fallback to Kumbakonam town center)
    let partnerLat = KUMBAKONAM_GEOFENCE.center.latitude;
    let partnerLng = KUMBAKONAM_GEOFENCE.center.longitude;
    let hasValidGps = false;

    if (loc && loc.latitude != null && loc.longitude != null) {
      const pLat = Number(loc.latitude);
      const pLng = Number(loc.longitude);
      if (!isNaN(pLat) && !isNaN(pLng) && (pLat !== 0 || pLng !== 0)) {
        partnerLat = pLat;
        partnerLng = pLng;
        hasValidGps = true;
      }
    }

    const lastUpdate = loc && loc.last_updated ? new Date(loc.last_updated).getTime() : 0;
    const isLocationActiveNow = hasValidGps && loc && loc.is_online === true && (now - lastUpdate <= LOCATION_ACTIVE_WINDOW_MS);
    const distance = calculateDistanceKm(custLat, custLng, partnerLat, partnerLng);

    const candidateObj = {
      partner_id: dpId,
      name: dp.name || 'Delivery Partner',
      phone: dp.mobile_number || '',
      latitude: partnerLat,
      longitude: partnerLng,
      distance_km: distance
    };

    if (preBillIds.has(key)) {
      // Pre-bill partner (already has 1 order, still at shop / hasn't sent bill yet)
      batchCandidates.push(candidateObj);
    } else if (isLocationActiveNow) {
      activeCandidates.push(candidateObj);
    } else {
      fallbackCandidates.push(candidateObj);
    }
  }

  // 5. Progressive Ring Dispatch — Expanding radius search (500m → 1km → 2km → 3.5km → 5km)
  // Priority 1: Active candidates (online + fresh GPS within 5min)
  const rings = (customRings && Array.isArray(customRings) && customRings.length > 0)
    ? customRings
    : DISPATCH_RINGS_KM;

  for (const ringKm of rings) {
    const inRing = activeCandidates.filter(c => c.distance_km <= ringKm);
    if (inRing.length > 0) {
      inRing.sort((a, b) => a.distance_km - b.distance_km);
      console.log(`🎯 [Ring Dispatch] Ring ${ringKm}km → ${inRing.length} active free partner(s). Nearest: ${inRing[0].partner_id} (${inRing[0].distance_km}km)`);
      return inRing;
    }
    console.log(`🔍 [Ring Dispatch] Ring ${ringKm}km → No active free partners. Expanding...`);
  }

  // Priority 2: Fallback candidates (stale GPS or offline flag missing) — same ring logic
  for (const ringKm of rings) {
    const inRing = fallbackCandidates.filter(c => c.distance_km <= ringKm);
    if (inRing.length > 0) {
      inRing.sort((a, b) => a.distance_km - b.distance_km);
      console.log(`🔄 [Ring Dispatch] Fallback Ring ${ringKm}km → ${inRing.length} free partner(s). Nearest: ${inRing[0].partner_id} (${inRing[0].distance_km}km)`);
      return inRing;
    }
  }

  // Priority 3: Pre-Bill Batch Candidates (Partners with 1-2 orders who haven't sent bill yet, max 3)
  for (const ringKm of DISPATCH_RINGS_KM) {
    const inRing = batchCandidates.filter(c => c.distance_km <= ringKm);
    if (inRing.length > 0) {
      inRing.sort((a, b) => a.distance_km - b.distance_km);
      console.log(`📦 [Batch Ring Dispatch] Ring ${ringKm}km → ${inRing.length} pre-bill partner(s) eligible for batch order (up to ${MAX_ACTIVE_ORDERS_PER_PARTNER}). Nearest: ${inRing[0].partner_id} (${inRing[0].distance_km}km)`);
      return inRing;
    }
  }

  console.log(`⚠️ [Ring Dispatch] No partners found in any ring (max ${rings[rings.length - 1]}km)`);
  return [];
}

/**
 * Find all available delivery partners sorted by proximity to customer coordinates.
 * Includes online partners who are free (completed/no active order) OR in pre-bill stage (haven't sent bill yet).
 * Excludes partners who are offline, already sent bill / in transit, have 2+ orders, have an unexpired pending offer, or declined/timed out this order.
 */
async function findAvailablePartners(customerLat, customerLng, excludedPartnerIds = [], excludeOrderId = null, customRings = null, { onlyTesterPartners = false } = {}) {
  try {
    const state = await getOnlinePartnerState(excludeOrderId, { onlyTesterPartners });
    return rankAvailablePartnersFromState(state, customerLat, customerLng, excludedPartnerIds, customRings);
  } catch (err) {
    console.error('Error finding available partners:', err);
    return [];
  }
}

async function assignPartnerInternal(orderDoc, originLat, originLng, { includeStats = false } = {}) {
  if (!orderDoc) return includeStats ? { assignedPartner: null, partnerStats: null } : null;

  const isWelcomeOffer = orderDoc.is_welcome_offer === true ||
    orderDoc.order_type === 'welcome_offer' ||
    (orderDoc.item_name && /welcome\s*offer|crushing\s*offer/i.test(orderDoc.item_name));

  const excluded = [
    ...(orderDoc.declined_partners || []),
    ...(orderDoc.timed_out_partners || [])
  ];

  if (orderDoc.current_assigned_partner_id) {
    excluded.push(orderDoc.current_assigned_partner_id);
  }

  let refLat = originLat != null ? originLat : orderDoc.customer_latitude;
  let refLng = originLng != null ? originLng : orderDoc.customer_longitude;
  let ringsToUse = DISPATCH_RINGS_KM;

  if (isWelcomeOffer) {
    refLat = MAHAMAHAM_KULAM_CENTER.latitude;
    refLng = MAHAMAHAM_KULAM_CENTER.longitude;
    ringsToUse = WELCOME_OFFER_RINGS_KM;
    console.log(`🎁 [Welcome Offer Dispatch] Routing Order #${orderDoc.order_id} around Mahamaham Kulam (${refLat}, ${refLng}) using rings: 500m → 1km → 2km...`);
  }

  const onlyTesterPartners = orderDoc.is_test_order === true;
  let state = await getOnlinePartnerState(orderDoc.order_id, { onlyTesterPartners });
  let candidates = rankAvailablePartnersFromState(state, refLat, refLng, excluded, ringsToUse);

  let nextPartner = null;
  for (const candidate of candidates) {
    if (tryReservePartnerOffer(candidate.partner_id, orderDoc.order_id)) {
      nextPartner = candidate;
      break;
    }
  }

  // If every candidate in the first ring was concurrently claimed while awaiting DB,
  // re-evaluate once so outer-ring / pre-bill partners are still considered.
  if (!nextPartner && candidates.length > 0) {
    state = await getOnlinePartnerState(orderDoc.order_id, { onlyTesterPartners });
    candidates = rankAvailablePartnersFromState(state, refLat, refLng, excluded, ringsToUse);
    for (const candidate of candidates) {
      if (tryReservePartnerOffer(candidate.partner_id, orderDoc.order_id)) {
        nextPartner = candidate;
        break;
      }
    }
  }

  const timeoutSeconds = orderDoc.assignment_timeout_seconds || 60;
  const now = new Date();

  if (nextPartner) {
    orderDoc.current_assigned_partner_id = nextPartner.partner_id;
    orderDoc.assignment_expires_at = new Date(now.getTime() + timeoutSeconds * 1000);

    if (!orderDoc.assignment_history) {
      orderDoc.assignment_history = [];
    }

    orderDoc.assignment_history.push({
      partner_id: nextPartner.partner_id,
      partner_name: nextPartner.name,
      distance_km: nextPartner.distance_km,
      offered_at: now,
      status: 'offered'
    });

    console.log(`📍 [Order Dispatch] Order ${orderDoc.order_id} routed to closest partner: ${nextPartner.partner_id} (${nextPartner.distance_km} km away). ${timeoutSeconds}s timer expires at ${orderDoc.assignment_expires_at.toISOString()}`);
  } else {
    console.log(`⚠️ [Order Dispatch] Order ${orderDoc.order_id}: No available partners registered or online right now (or full cycle of candidates completed).`);
    orderDoc.current_assigned_partner_id = null;
    orderDoc.assignment_expires_at = null;
  }

  if (!includeStats) {
    return nextPartner;
  }

  const partnerStats = computeStatsFromState(state, nextPartner ? nextPartner.partner_id : null);
  return { assignedPartner: nextPartner, partnerStats };
}

/**
 * Assigns or reassigns an order to the next closest available delivery partner.
 * Sets a 25-second acceptance window per partner.
 * Strictly assigns to ONE partner at a time.
 */
async function assignNextClosestPartner(orderDoc, originLat, originLng) {
  return await assignPartnerInternal(orderDoc, originLat, originLng, { includeStats: false });
}

/**
 * Assigns partner for a newly placed order and returns partner_stats from the same snapshot
 * to avoid querying MongoDB twice in POST /api/order/create.
 */
async function assignPartnerForNewOrder(orderDoc, originLat, originLng) {
  return await assignPartnerInternal(orderDoc, originLat, originLng, { includeStats: true });
}

let isReassigningExpired = false;

const {
  emitPartnerNewOrder,
  emitPartnerOrderUnassigned,
  emitOrderStatusUpdated,
  emitCustomerPartnerAvailable
} = require('./socketService');

/**
 * Check all pending orders and automatically reassign any order where the
 * currently assigned partner failed to accept within their timeout window.
 */
async function checkAndReassignExpiredOrders() {
  if (isReassigningExpired) return 0;
  isReassigningExpired = true;
  try {
    const now = new Date();
    const expiredOrders = await Order.find({
      status: 'pending',
      $or: [
        { current_assigned_partner_id: null },
        { current_assigned_partner_id: { $ne: null }, assignment_expires_at: { $lte: now } }
      ]
    });

    if (expiredOrders.length === 0) return 0;

    let reassignedCount = 0;
    let cachedPublicFallbackStats = null;
    let cachedTesterFallbackStats = null;
    for (let order of expiredOrders) {
      let reservedPartnerId = null;
      try {
        const timedOutPartnerId = order.current_assigned_partner_id;
        if (timedOutPartnerId) {
          console.log(`⏰ [Order Dispatch] Order ${order.order_id} offer to partner ${timedOutPartnerId} timed out without accept. Reassigning to next closest partner...`);

          // Record timeout in timed_out_partners and assignment_history
          if (!order.timed_out_partners) order.timed_out_partners = [];
          if (!isPartnerInList(timedOutPartnerId, order.timed_out_partners)) {
            order.timed_out_partners.push(timedOutPartnerId);
          }

          if (order.assignment_history && order.assignment_history.length > 0) {
            for (let i = order.assignment_history.length - 1; i >= 0; i--) {
              if (partnerIdsMatch(order.assignment_history[i].partner_id, timedOutPartnerId) && order.assignment_history[i].status === 'offered') {
                order.assignment_history[i].status = 'timeout';
                order.assignment_history[i].responded_at = now;
                break;
              }
            }
          }
        } else {
          console.log(`⏳ [Order Dispatch] Order ${order.order_id} has no assigned partner. Attempting to route to nearest available partner...`);
        }

        // Reassign to next closest partner (welcome offer uses Mahamaham Kulam center)
        const isOffer = order.is_welcome_offer === true ||
          order.order_type === 'welcome_offer' ||
          (order.item_name && /welcome\s*offer|crushing\s*offer/i.test(order.item_name));
        const reassignLat = isOffer ? MAHAMAHAM_KULAM_CENTER.latitude : order.customer_latitude;
        const reassignLng = isOffer ? MAHAMAHAM_KULAM_CENTER.longitude : order.customer_longitude;

        const nextPartner = await assignNextClosestPartner(order, reassignLat, reassignLng);
        if (nextPartner && nextPartner.partner_id) {
          reservedPartnerId = nextPartner.partner_id;
        }
        if (!nextPartner) {
          // Full cycle ended or no partners available!
          const isTestOrd = order.is_test_order === true;
          let stats;
          if (isTestOrd) {
            if (!cachedTesterFallbackStats) {
              cachedTesterFallbackStats = await getPartnerAvailabilityStats({ onlyTesterPartners: true });
            }
            stats = cachedTesterFallbackStats;
          } else {
            if (!cachedPublicFallbackStats) {
              cachedPublicFallbackStats = await getPartnerAvailabilityStats();
            }
            stats = cachedPublicFallbackStats;
          }
          const hadAttempts = (order.declined_partners && order.declined_partners.length > 0) ||
                              (order.timed_out_partners && order.timed_out_partners.length > 0);
          const elapsedSec = (now.getTime() - new Date(order.created_at || now).getTime()) / 1000;

          if (stats.zero_online || stats.all_busy || hadAttempts || elapsedSec >= 15) {
            const cancelReasonCode = stats.zero_online
              ? 'zero_online'
              : (stats.all_busy ? 'all_busy' : 'no_partner_available');

            // Atomically cancel only if still pending & unassigned so a concurrent partner accept is never overwritten
            // Use $addToSet for declined_partners/timed_out_partners so concurrent declines are preserved
            const cancelledOrderDoc = await Order.findOneAndUpdate(
              { _id: order._id, status: 'pending', partner_id: null },
              {
                $set: {
                  status: 'cancelled',
                  cancel_reason: cancelReasonCode,
                  current_assigned_partner_id: null,
                  assignment_expires_at: null,
                  cancelled_at: now,
                  cancelled_by: 'system_no_partner',
                  assignment_history: order.assignment_history || []
                },
                $addToSet: {
                  declined_partners: { $each: order.declined_partners || [] },
                  timed_out_partners: { $each: order.timed_out_partners || [] }
                }
              },
              { returnDocument: 'after' }
            );

            if (!cancelledOrderDoc) {
              console.log(`🛡️ [Order Dispatch] Order ${order.order_id} was already accepted before auto-cancel (${cancelReasonCode}); skipping cancel.`);
              continue;
            }

            console.log(`🛑 [Order Dispatch] Order ${order.order_id}: No available partners (${cancelReasonCode}). Auto-cancelled.`);
            order = cancelledOrderDoc;

            // Save DB notification for customer so "No Delivery Partner Available" is always delivered
            if (order.user_id) {
              try {
                const notifIdNoPartner = await getNextSequence('notification_id', 'NOTIF-', 4);
                const notifTitle = cancelReasonCode === 'all_busy'
                  ? 'All Delivery Partners Busy'
                  : 'No Delivery Partners Available Now';
                const notifMsg = cancelReasonCode === 'zero_online'
                  ? 'No delivery partners are currently online in your area. We will notify you as soon as a delivery partner becomes available.'
                  : (cancelReasonCode === 'all_busy'
                    ? 'All our delivery partners are currently busy with ongoing deliveries. We will notify you as soon as a delivery partner becomes available.'
                    : 'None of our delivery partners were able to accept your order right now. We will notify you as soon as a delivery partner becomes available.');
                await Notification.create({
                  notification_id: notifIdNoPartner,
                  recipient_id: order.user_id,
                  recipient_type: 'customer',
                  order_id: order.order_id,
                  type: 'no_partner_available',
                  title: notifTitle,
                  message: notifMsg,
                  is_read: false
                });
              } catch (nErr) {
                console.warn(`Error saving no-partner notification for order ${order.order_id}:`, nErr.message);
              }
            }

            // Auto-register waiting customer only for real (non-test) orders (and only once per order_id)
            if (!isTestOrd) {
              try {
                const alreadyRegistered = order.order_id
                  ? await WaitingCustomer.exists({ order_id: order.order_id })
                  : false;
                if (!alreadyRegistered) {
                  await WaitingCustomer.findOneAndUpdate(
                    {
                      $or: [
                        ...(order.user_id ? [{ user_id: order.user_id }] : []),
                        ...(order.customer_phone ? [{ customer_phone: order.customer_phone }] : [])
                      ],
                      notified: false
                    },
                    {
                      user_id: order.user_id || '',
                      customer_name: order.customer_name || 'Customer',
                      customer_phone: order.customer_phone || '',
                      reason: cancelReasonCode,
                      order_id: order.order_id,
                      item_name: order.item_name || '',
                      quantity: Number(order.quantity) || 1,
                      budget: Number(order.budget) || 0,
                      delivery_address: order.delivery_address || '',
                      order_type: order.order_type || 'regular',
                      is_welcome_offer: order.is_welcome_offer === true,
                      requested_at: new Date(),
                      notified: false
                    },
                    { upsert: true, new: true, setDefaultsOnInsert: true }
                  );
                  console.log(`📝 [Order Dispatch] Auto-registered waiting customer for order ${order.order_id}`);
                }
              } catch (wErr) {
                console.warn(`Error auto-registering waiting customer for order ${order.order_id}:`, wErr.message);
              }
            }
          }
        }
        if (order.status !== 'cancelled') {
          // Guard against overwriting a concurrent decline that happened while choosing nextPartner
          const saveFilter = { _id: order._id, status: 'pending' };
          if (nextPartner && nextPartner.partner_id) {
            saveFilter.declined_partners = { $nin: buildPartnerIdVariants(nextPartner.partner_id) };
          }
          const savedDoc = await Order.findOneAndUpdate(
            saveFilter,
            {
              $set: {
                current_assigned_partner_id: order.current_assigned_partner_id,
                assignment_expires_at: order.assignment_expires_at,
                assignment_history: order.assignment_history || []
              },
              $addToSet: {
                timed_out_partners: { $each: order.timed_out_partners || [] }
              }
            },
            { returnDocument: 'after' }
          );
          if (!savedDoc) {
            // Concurrent decline or accept won the race; do not re-emit stale partner offer
            console.log(`🛡️ [Order Dispatch] Skipped stale reassign save for ${order.order_id} (concurrent decline/accept).`);
            continue;
          }
          order = savedDoc;
        }
        reassignedCount++;

        if (timedOutPartnerId && (!nextPartner || !partnerIdsMatch(timedOutPartnerId, nextPartner.partner_id))) {
          emitPartnerOrderUnassigned(timedOutPartnerId, {
            order_id: order.order_id,
            reason: order.status === 'cancelled' ? 'cancelled' : 'timeout'
          });
        }
        if (nextPartner) {
          const blockState = await getPartnerAcceptBlockState(nextPartner.partner_id, {
            excludeOrderId: order.order_id
          });
          if (blockState.blocked) {
            console.log(`🛡️ [Cooldown Guard] Unassigning Order #${order.order_id} from ${nextPartner.partner_id} (reason=${blockState.reason}, remaining=${blockState.cooldownRemainingSeconds}s)`);
            await Order.updateOne(
              { order_id: order.order_id, status: 'pending', current_assigned_partner_id: nextPartner.partner_id },
              { $set: { current_assigned_partner_id: null, assignment_expires_at: null } }
            );
          } else {
            emitPartnerNewOrder(nextPartner.partner_id, order);
          }
        } else if (order.status === 'cancelled') {
          emitOrderStatusUpdated(order, { event: 'cancelled' });
        }
      } catch (orderSaveErr) {
        console.warn(`Safe handling for order ${order.order_id}:`, orderSaveErr.message);
      } finally {
        if (reservedPartnerId) {
          releasePartnerReservation(reservedPartnerId, order.order_id);
        }
      }
    }

    return reassignedCount;
  } catch (err) {
    console.error('Error during checkAndReassignExpiredOrders:', err);
    return 0;
  } finally {
    isReassigningExpired = false;
  }
}

/**
 * Calculates current real-time delivery partner availability metrics
 * using the exact same rules as findAvailablePartners:
 * - Online: DeliveryPerson.dp_status === 'online' AND LiveLocation.is_online !== false
 * - Available: Free (0 active orders) OR Pre-Bill (1 order before Send Bill)
 * - Busy: Sent bill / delivering / queued / 2+ orders / unexpired pending offer
 */
async function getPartnerAvailabilityStats({ onlyTesterPartners = false } = {}) {
  try {
    const state = await getOnlinePartnerState(null, { onlyTesterPartners });
    return computeStatsFromState(state);
  } catch (err) {
    console.error('Error getting partner availability stats:', err);
    return {
      total_online: 0,
      busy_count: 0,
      free_count: 0,
      strictly_free_count: 0,
      pre_bill_count: 0,
      available_count: 0,
      zero_online: true,
      all_busy: false
    };
  }
}

let isNotifyingWaitingCustomers = false;
let pendingWaitingNotifyRetry = false;

/**
 * Helper to check whether a waiting customer actually has an eligible available partner right now.
 */
async function hasEligiblePartnerForWaitingCustomer(customer, triggerPartnerId = '') {
  if (!customer) return false;
  if (customer.reason === 'zero_online' || customer.reason === 'all_busy') {
    return true;
  }
  let excluded = [];
  let lat = KUMBAKONAM_GEOFENCE.center.latitude;
  let lng = KUMBAKONAM_GEOFENCE.center.longitude;
  let isTestOrd = false;
  if (customer.order_id) {
    try {
      const ord = await Order.findOne({ order_id: customer.order_id })
        .select('declined_partners timed_out_partners customer_latitude customer_longitude is_welcome_offer order_type is_test_order')
        .lean();
      if (ord) {
        isTestOrd = ord.is_test_order === true;
        excluded = [...(ord.declined_partners || []), ...(ord.timed_out_partners || [])];
        if (ord.is_welcome_offer === true || ord.order_type === 'welcome_offer') {
          lat = MAHAMAHAM_KULAM_CENTER.latitude;
          lng = MAHAMAHAM_KULAM_CENTER.longitude;
        } else if (ord.customer_latitude != null && ord.customer_longitude != null) {
          lat = ord.customer_latitude;
          lng = ord.customer_longitude;
        }
      }
    } catch (_) {}
  }
  // If a specific partner explicitly toggled online or completed an order just now, allow re-notifying
  const effectiveExcluded = triggerPartnerId
    ? excluded.filter(id => !partnerIdsMatch(id, triggerPartnerId))
    : excluded;
  const candidates = await findAvailablePartners(lat, lng, effectiveExcluded, customer.order_id || null, null, { onlyTesterPartners: isTestOrd });
  return candidates.length > 0;
}

/**
 * Notifies customers who previously placed an order but couldn't get a delivery partner,
 * ONLY when at least 1 online partner is genuinely available (completed/free OR pre-bill).
 */
async function notifyWaitingCustomersThatPartnerIsAvailable(partnerInfo = {}) {
  if (isNotifyingWaitingCustomers) {
    pendingWaitingNotifyRetry = true;
    return 0;
  }
  isNotifyingWaitingCustomers = true;
  let notifiedCount = 0;
  try {
    const fourHoursAgo = new Date(Date.now() - 4 * 60 * 60 * 1000);
    const waitingList = await WaitingCustomer.find({
      notified: false,
      requested_at: { $gte: fourHoursAgo }
    }).sort({ requested_at: -1 });

    if (!waitingList || waitingList.length === 0) return 0;

    // Operational window applies only to offer orders; regular service runs 24/7
    const publicOfferOpen = await isPublicStoreOnline();

    // Check genuinely available real online partners (regular waiting customers are notified 24/7)
    const stats = await getPartnerAvailabilityStats({ onlyTesterPartners: false });
    if (stats.available_count <= 0) {
      return 0;
    }

    const triggerPartnerId = (partnerInfo && partnerInfo.partner_id)
      ? partnerInfo.partner_id.toString().trim()
      : '';
    const notifiedCustomerKeys = new Set();

    for (const customer of waitingList) {
      try {
        const userIdKey = (customer.user_id || '').toString().trim().toLowerCase();
        const phoneDigits = (customer.customer_phone || '').toString().replace(/\D/g, '');
        const phoneKey = phoneDigits.length >= 10 ? phoneDigits.slice(-10) : phoneDigits;
        const alreadyInPass =
          (userIdKey && notifiedCustomerKeys.has(`u:${userIdKey}`)) ||
          (phoneKey && notifiedCustomerKeys.has(`p:${phoneKey}`));

        if (alreadyInPass) {
          await WaitingCustomer.updateOne({ _id: customer._id, notified: false }, { $set: { notified: true } });
          continue;
        }

        if (customer.is_welcome_offer === true && !publicOfferOpen) {
          const isCustTester = await isTesterCustomer({
            userId: customer.user_id,
            phone: customer.customer_phone
          });
          if (!isCustTester) {
            continue;
          }
        }
        const eligible = await hasEligiblePartnerForWaitingCustomer(customer, triggerPartnerId);
        if (!eligible) {
          continue;
        }

        const targetRecipient = (customer.user_id || customer.customer_phone || '').toString().trim();
        if (!targetRecipient) {
          await WaitingCustomer.updateOne({ _id: customer._id }, { $set: { notified: true } });
          continue;
        }

        // Atomically claim this waiting entry so concurrent triggers can never notify the same user twice
        const claimed = await WaitingCustomer.findOneAndUpdate(
          { _id: customer._id, notified: false },
          { $set: { notified: true } },
          { new: true }
        );
        if (!claimed) {
          continue;
        }

        // Mark ALL other pending WaitingCustomer rows for this same customer as notified
        const sameCustomerOr = [
          ...(customer.user_id ? [{ user_id: customer.user_id }] : []),
          ...(customer.customer_phone ? [{ customer_phone: customer.customer_phone }] : [])
        ];
        if (sameCustomerOr.length > 0) {
          await WaitingCustomer.updateMany(
            { _id: { $ne: customer._id }, notified: false, $or: sameCustomerOr },
            { $set: { notified: true } }
          );
        }

        if (userIdKey) notifiedCustomerKeys.add(`u:${userIdKey}`);
        if (phoneKey) notifiedCustomerKeys.add(`p:${phoneKey}`);

        // Avoid creating duplicate partner_available notification for the same customer on the same IST day (max 1 per day)
        const startOfTodayIst = getStartOfTodayIstUtc();
        const recipientVariants = buildCustomerNotifRecipientVariants(
          customer.user_id,
          customer.customer_phone
        );
        if (recipientVariants.length > 0) {
          const alreadyNotifiedToday = await Notification.exists({
            type: 'partner_available',
            recipient_type: 'customer',
            recipient_id: { $in: recipientVariants },
            created_at: { $gte: startOfTodayIst }
          });
          if (alreadyNotifiedToday) {
            continue;
          }
        }
        // Fallback safety: never notify twice for the same order_id & recipient
        if (customer.order_id) {
          const existingNotif = await Notification.exists({
            type: 'partner_available',
            order_id: customer.order_id,
            recipient_id: targetRecipient
          });
          if (existingNotif) {
            continue;
          }
        }

        let itemName = (customer.item_name || '').toString().trim();
        let quantity = Number(customer.quantity) || 1;
        let budget = Number(customer.budget) || 0;
        let deliveryAddress = (customer.delivery_address || '').toString().trim();
        let orderType = (customer.order_type || 'regular').toString();
        let isWelcomeOffer = customer.is_welcome_offer === true;

        if ((!itemName || !budget) && customer.order_id) {
          try {
            const ord = await Order.findOne({ order_id: customer.order_id })
              .select('item_name quantity budget delivery_address order_type is_welcome_offer')
              .lean();
            if (ord) {
              if (!itemName && ord.item_name) itemName = ord.item_name.toString().trim();
              if (ord.quantity) quantity = Number(ord.quantity) || 1;
              if (!budget && ord.budget) budget = Number(ord.budget) || 0;
              if (!deliveryAddress && ord.delivery_address) deliveryAddress = ord.delivery_address.toString().trim();
              if (ord.order_type) orderType = ord.order_type.toString();
              if (ord.is_welcome_offer === true) isWelcomeOffer = true;
            }
          } catch (_) {}
        }

        const orderSnapshot = {
          order_id: customer.order_id || '',
          item_name: itemName,
          quantity,
          budget,
          delivery_address: deliveryAddress,
          order_type: orderType,
          is_welcome_offer: isWelcomeOffer
        };

        const notifMessage = itemName
          ? `A delivery partner is now available! Would you like to continue your previous order for "${itemName}"${budget > 0 ? ` (Qty: ${quantity}, ₹${budget})` : ''}?`
          : 'A delivery partner is now online and available in your area! Would you like to continue your previous order?';

        const notifId = await getNextSequence('notification_id', 'NOTIF-', 4);
        await Notification.create({
          notification_id: notifId,
          recipient_id: targetRecipient,
          recipient_type: 'customer',
          order_id: customer.order_id || null,
          order_snapshot: orderSnapshot,
          type: 'partner_available',
          title: '🛵 Delivery Partner Available Now!',
          message: notifMessage,
          is_read: false
        });

        notifiedCount++;
        emitCustomerPartnerAvailable(targetRecipient, {
          notification_id: notifId,
          title: '🛵 Delivery Partner Available Now!',
          message: notifMessage,
          order_id: customer.order_id || '',
          order_snapshot: orderSnapshot
        });
        console.log(`🔔 [Partner Available] Notified waiting customer ${targetRecipient} once (available partners: ${stats.available_count})`);
      } catch (err) {
        console.error(`Error notifying waiting customer ${customer.user_id}:`, err.message);
      }
    }
    return notifiedCount;
  } catch (err) {
    console.error('Error in notifyWaitingCustomersThatPartnerIsAvailable:', err);
    return 0;
  } finally {
    isNotifyingWaitingCustomers = false;
    if (pendingWaitingNotifyRetry) {
      pendingWaitingNotifyRetry = false;
      setImmediate(() => {
        notifyWaitingCustomersThatPartnerIsAvailable(partnerInfo).catch(() => {});
      });
    }
  }
}

/**
 * Background safety check: if any customer is waiting and a genuinely online
 * available (free or pre-bill) partner exists, notify immediately even if an event was missed.
 */
async function checkAndNotifyWaitingCustomersIfPartnerAvailable() {
  if (isNotifyingWaitingCustomers) return 0;
  try {
    const fourHoursAgo = new Date(Date.now() - 4 * 60 * 60 * 1000);
    const hasWaiting = await WaitingCustomer.exists({
      notified: false,
      requested_at: { $gte: fourHoursAgo }
    });
    if (!hasWaiting) return 0;

    return await notifyWaitingCustomersThatPartnerIsAvailable({ source: 'background_check' });
  } catch (err) {
    return 0;
  }
}

/**
 * Calculate delivery fee based on distance from hotel/shop (partner location) to customer.
 * Delivery charges are currently disabled (FREE / ₹0).
 * @param {number} distanceKm - Distance in km from partner (hotel) to customer
 * @returns {number} Delivery fee in rupees (0)
 */
function calculateDeliveryFee(distanceKm) {
  return 0;
}

/**
 * Automatically activate a queued 2nd order when a delivery partner completes their 1st order.
 * Preserves offer vs normal order flow:
 * - Offer orders (or normal orders with price range already accepted) transition to 'purchasing_food'
 * - Normal orders without price range approval transition to 'accepted' so price acknowledgement runs properly
 */
async function promoteQueuedOrder(queuedOrder, partnerId, completedOrderId = null) {
  if (!queuedOrder) return null;
  const partnerVariants = buildPartnerIdVariants(partnerId || queuedOrder.partner_id);
  const isWelcomeOffer =
    queuedOrder.is_welcome_offer === true ||
    (queuedOrder.order_type || '').toString().toLowerCase().trim() === 'welcome_offer';
  const isPriceRangeAccepted =
    (queuedOrder.price_range_status || '').toString().toLowerCase().trim() === 'accepted';
  const nextStatus = (isWelcomeOffer || isPriceRangeAccepted) ? 'purchasing_food' : 'accepted';

  console.log(`🚀 [Batch Order Activation] Partner ${partnerId}${completedOrderId ? ` completed #${completedOrderId}` : ''}. Activating queued ${isWelcomeOffer ? 'OFFER' : 'NORMAL'} Order #${queuedOrder.order_id} -> ${nextStatus}`);
  queuedOrder.status = nextStatus;
  queuedOrder.queued_behind_order_id = null;
  await queuedOrder.save();

  // Keep secondary tasks resilient and non-fatal
  setImmediate(async () => {
    try {
      await LiveLocation.updateMany(
        { partner_id: { $in: partnerVariants } },
        {
          status: nextStatus === 'purchasing_food' ? 'purchasing' : 'delivering',
          order_id: queuedOrder.order_id
        }
      );
    } catch (_) { }

    try {
      if (queuedOrder.user_id) {
        const notifIdCust = await getNextSequence('notification_id', 'NOTIF-', 4);
        await Notification.create({
          notification_id: notifIdCust,
          recipient_id: queuedOrder.user_id,
          recipient_type: 'customer',
          order_id: queuedOrder.order_id,
          title: '🛵 Partner is Processing Your Order!',
          message: 'Your delivery partner has completed their previous order and is now proceeding with your order! Live tracking is now active.'
        });
      }

      const notifIdPartner = await getNextSequence('notification_id', 'NOTIF-', 4);
      await Notification.create({
        notification_id: notifIdPartner,
        recipient_id: partnerId || queuedOrder.partner_id,
        recipient_type: 'partner',
        order_id: queuedOrder.order_id,
        title: `📦 Order #${queuedOrder.order_id} is Now Active!`,
        message: nextStatus === 'purchasing_food'
          ? `Previous order completed! Order #${queuedOrder.order_id} is now active. Please open Order & Customer Bill.`
          : `Previous order completed! Order #${queuedOrder.order_id} is now active. Please confirm price range with customer and proceed to bill.`
      });
    } catch (notifErr) {
      console.error('Error sending queued order notification:', notifErr.message);
    }
  });

  return queuedOrder;
}

/**
 * Automatically activate a queued order when a delivery partner completes their active order:
 * - If exactly 1 queued order remains -> promote it immediately.
 * - If 2+ queued orders remain (e.g. Order #2 & Order #3 after completing #1) -> leave them queued
 *   so the delivery partner can choose which order to deliver next via POST /api/order/activate-queued.
 */
async function activateNextQueuedOrder(partnerId, completedOrderId) {
  if (!partnerId) return null;
  try {
    const partnerVariants = buildPartnerIdVariants(partnerId);
    // Safety guard for multi-order batching (up to 3): if another primary active order still exists
    // (e.g. a queued order was cancelled while Order #1 is still active), do NOT promote another queued order yet.
    const stillActivePrimary = await Order.findOne({
      partner_id: { $in: partnerVariants },
      order_id: { $ne: completedOrderId },
      status: { $in: ['accepted', 'purchasing_food', 'bill_sent', 'picked_up', 'in_transit'] }
    }).select('order_id').lean();
    if (stillActivePrimary) {
      console.log(`ℹ️ [Batch Order Activation] Partner ${partnerId} still has active primary Order #${stillActivePrimary.order_id}; keeping queued orders waiting.`);
      return null;
    }

    const queuedOrders = await Order.find({
      partner_id: { $in: partnerVariants },
      status: 'queued_accepted'
    }).sort({ created_at: 1 });

    if (queuedOrders.length === 0) {
      return null;
    }

    // If 2+ queued orders remain, wait for partner choice instead of auto-activating Order #2
    if (queuedOrders.length >= 2) {
      console.log(`🧭 [Batch Order Choice] Partner ${partnerId} completed #${completedOrderId}. ${queuedOrders.length} queued orders remain (${queuedOrders.map(q => q.order_id).join(', ')}); awaiting partner choice.`);
      await Order.updateMany(
        { _id: { $in: queuedOrders.map(q => q._id) } },
        { $set: { queued_behind_order_id: null } }
      );
      return null;
    }

    // Only 1 queued order left -> auto-promote immediately
    return await promoteQueuedOrder(queuedOrders[0], partnerId, completedOrderId);
  } catch (err) {
    console.error('Error in activateNextQueuedOrder:', err);
  }
  return null;
}

/**
 * Live MongoDB guard checking whether a partner is currently blocked from receiving
 * any new pending order assignment, Socket event, or FCM alarm push (e.g. during
 * the 60-second queue accept cooldown, late-stage delivery, or max 3 active orders).
 */
async function getPartnerAcceptBlockState(partnerId, { excludeOrderId = null } = {}) {
  if (!partnerId) {
    return {
      blocked: true,
      reason: 'missing_partner_id',
      activeOrderCount: 0,
      cooldownRemainingSeconds: 0,
      nextOrderAvailableAt: null
    };
  }

  const rawId = partnerId.toString().trim();
  const variantSet = new Set(buildPartnerIdVariants(rawId));
  try {
    const dp = await DeliveryPerson.findOne({
      $or: [
        { DP_id: { $in: Array.from(variantSet) } },
        { mobile_number: rawId }
      ]
    }).select('DP_id mobile_number').lean();
    if (dp && dp.DP_id) {
      for (const v of buildPartnerIdVariants(dp.DP_id)) variantSet.add(v);
    }
    if (dp && dp.mobile_number) {
      variantSet.add(dp.mobile_number.toString().trim());
    }
  } catch (_) {}

  const orderQuery = {
    partner_id: { $in: Array.from(variantSet) },
    status: { $in: ['accepted', 'purchasing_food', 'bill_sent', 'picked_up', 'in_transit', 'queued_accepted'] }
  };
  if (excludeOrderId) {
    orderQuery.order_id = { $ne: excludeOrderId };
  }

  const activeOrders = await Order.find(orderQuery)
    .select('order_id status bill_confirmed accepted_at created_at')
    .lean();

  if (activeOrders.length === 0) {
    return {
      blocked: false,
      reason: null,
      activeOrderCount: 0,
      cooldownRemainingSeconds: 0,
      nextOrderAvailableAt: null
    };
  }

  if (activeOrders.length >= MAX_ACTIVE_ORDERS_PER_PARTNER) {
    return {
      blocked: true,
      reason: 'max_active_orders',
      activeOrderCount: activeOrders.length,
      cooldownRemainingSeconds: 0,
      nextOrderAvailableAt: null
    };
  }

  const hasLateStage = activeOrders.some(
    o => ['bill_sent', 'picked_up', 'in_transit'].includes(o.status) || o.bill_confirmed === true
  );
  if (hasLateStage) {
    return {
      blocked: true,
      reason: 'late_stage',
      activeOrderCount: activeOrders.length,
      cooldownRemainingSeconds: 0,
      nextOrderAvailableAt: null
    };
  }

  const lastAcceptedMs = activeOrders.reduce((maxMs, o) => {
    const ts = o.accepted_at
      ? new Date(o.accepted_at).getTime()
      : (o.created_at ? new Date(o.created_at).getTime() : 0);
    return ts > maxMs ? ts : maxMs;
  }, 0);
  const nowMs = Date.now();
  if (lastAcceptedMs > 0 && nowMs < lastAcceptedMs + BATCH_ACCEPT_COOLDOWN_MS) {
    const cooldownEndMs = lastAcceptedMs + BATCH_ACCEPT_COOLDOWN_MS;
    return {
      blocked: true,
      reason: 'accept_cooldown',
      activeOrderCount: activeOrders.length,
      cooldownRemainingSeconds: Math.ceil((cooldownEndMs - nowMs) / 1000),
      nextOrderAvailableAt: new Date(cooldownEndMs).toISOString()
    };
  }

  const primaryOrders = activeOrders.filter(o => o.status !== 'queued_accepted');
  const primaryPreBill =
    primaryOrders.length === 1 &&
    ['accepted', 'purchasing_food'].includes(primaryOrders[0].status) &&
    primaryOrders[0].bill_confirmed !== true;
  if (!primaryPreBill) {
    return {
      blocked: true,
      reason: 'busy_active_order',
      activeOrderCount: activeOrders.length,
      cooldownRemainingSeconds: 0,
      nextOrderAvailableAt: null
    };
  }

  return {
    blocked: false,
    reason: null,
    activeOrderCount: activeOrders.length,
    cooldownRemainingSeconds: 0,
    nextOrderAvailableAt: null
  };
}

module.exports = {
  KUMBAKONAM_GEOFENCE,
  MAX_ACTIVE_ORDERS_PER_PARTNER,
  BATCH_ACCEPT_COOLDOWN_MS,
  MAHAMAHAM_KULAM_CENTER,
  WELCOME_OFFER_RINGS_KM,
  calculateDistanceKm,
  isWithinKumbakonam,
  partnerIdsMatch,
  toCanonicalId,
  isPartnerInList,
  findAvailablePartners,
  assignNextClosestPartner,
  assignPartnerForNewOrder,
  releasePartnerReservation,
  getPartnerAcceptBlockState,
  checkAndReassignExpiredOrders,
  getPartnerAvailabilityStats,
  notifyWaitingCustomersThatPartnerIsAvailable,
  checkAndNotifyWaitingCustomersIfPartnerAvailable,
  getStartOfTodayIstUtc,
  calculateDeliveryFee,
  activateNextQueuedOrder,
  promoteQueuedOrder
};
