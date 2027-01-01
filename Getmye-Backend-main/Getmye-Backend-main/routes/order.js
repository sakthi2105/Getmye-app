const express = require('express');
const router = express.Router();
const Order = require('../models/Order');
const Profile = require('../models/Profile');
const DeliveryPerson = require('../models/DeliveryPerson');
const LiveLocation = require('../models/LiveLocation');
const OfferBanner = require('../models/OfferBanner');
const { getNextSequence } = require('../models/Counter');
const WaitingCustomer = require('../models/WaitingCustomer');
const {
  hasCustomerCompletedOrderToday,
  getActiveOfferBannerForToday,
  decrementOfferStockForAcceptedOrder,
  restoreOfferStockForCancelledOrder
} = require('../services/offerService');
const {
  KUMBAKONAM_GEOFENCE,
  MAHAMAHAM_KULAM_CENTER,
  MAX_ACTIVE_ORDERS_PER_PARTNER,
  BATCH_ACCEPT_COOLDOWN_MS,
  isWithinKumbakonam,
  partnerIdsMatch,
  isPartnerInList,
  assignNextClosestPartner,
  assignPartnerForNewOrder,
  releasePartnerReservation,
  getPartnerAcceptBlockState,
  getPartnerAvailabilityStats,
  notifyWaitingCustomersThatPartnerIsAvailable,
  getStartOfTodayIstUtc,
  activateNextQueuedOrder,
  promoteQueuedOrder
} = require('../services/orderDispatchService');
const {
  buildOrderIdVariants,
  buildPartnerIdVariants,
  buildPhoneVariants
} = require('../utils/idVariants');
const {
  isTesterPhone,
  isTesterCustomer,
  isTesterPartner,
  isPublicStoreOnline
} = require('../utils/testerWhitelist');
const {
  emitPartnerNewOrder,
  emitPartnerOrderUnassigned,
  emitPartnerOrderCancelled,
  emitOrderStatusUpdated,
  emitOrderMessage
} = require('../services/socketService');

// POST /api/order/create - Customer places a new order
router.post('/create', async (req, res) => {
  try {
    const {
      user_id,
      customer_name,
      customer_phone,
      delivery_address,
      item_name,
      quantity,
      budget,
      cod_otp,
      customer_latitude,
      customer_longitude,
      is_welcome_offer,
      order_type,
      client_request_id
    } = req.body;
    if (!user_id || !delivery_address || !item_name) {
      return res.status(400).json({ error: 'user_id, delivery_address, and item_name are required' });
    }

    const cleanClientReqId = client_request_id ? client_request_id.toString().trim() : '';
    if (cleanClientReqId) {
      const existingByReqId = await Order.findOne({ client_request_id: cleanClientReqId }).lean();
      if (existingByReqId) {
        console.log(`🛡️ [Idempotency] Duplicate order create prevented for client_request_id=${cleanClientReqId} -> ${existingByReqId.order_id}`);
        return res.status(200).json({
          success: true,
          duplicate_prevented: true,
          message: 'Order already created',
          assigned_partner_id: existingByReqId.current_assigned_partner_id || existingByReqId.partner_id || null,
          order: existingByReqId
        });
      }
    }

    const explicitRegular = order_type === 'regular' || is_welcome_offer === false;
    const isWelcomeOffer = !explicitRegular && (
      is_welcome_offer === true ||
      order_type === 'welcome_offer'
    );

    const [isPublicStoreOpen, isTester] = await Promise.all([
      isPublicStoreOnline(),
      isTesterCustomer({ userId: user_id, phone: customer_phone })
    ]);

    // Operational window applies ONLY to offer orders; regular service stays open 24/7
    if (isWelcomeOffer && !isPublicStoreOpen && !isTester) {
      return res.status(403).json({
        success: false,
        error: 'OFFER_CLOSED',
        message: 'Offer orders are currently closed. You can place a regular order anytime!'
      });
    }

    const isTestOrder = isWelcomeOffer && !isPublicStoreOpen && isTester;

    // 0. Daily Offer Eligibility & Live Stock Check (resets daily at 12:00 AM IST; bypassed for closed-live test orders)
    if (isWelcomeOffer && !isTestOrder) {
      const dailyStatus = await hasCustomerCompletedOrderToday(Order, user_id, customer_phone);
      if (dailyStatus.hasCompletedToday) {
        return res.status(400).json({
          success: false,
          error: 'OFFER_ALREADY_CLAIMED_TODAY',
          message: 'You have already completed today\'s offer order! You can place regular orders for the rest of the day.'
        });
      }

      const activeBanner = await getActiveOfferBannerForToday();
      if (activeBanner && (Number(activeBanner.stock_remaining) || 0) <= 0) {
        return res.status(400).json({
          success: false,
          error: 'OFFER_OUT_OF_STOCK',
          message: 'Today\'s offer stock is sold out!'
        });
      }
    }

    // 1. Location-Based Geo-Fencing: Exclusively in Kumbakonam Town
    let finalLat = customer_latitude != null ? Number(customer_latitude) : null;
    let finalLng = customer_longitude != null ? Number(customer_longitude) : null;

    if (finalLat != null && finalLng != null && !isNaN(finalLat) && !isNaN(finalLng) && (finalLat !== 0 || finalLng !== 0)) {
      const allowed = isWithinKumbakonam(finalLat, finalLng);
      if (!allowed) {
        console.log(`⛔ Geofence Blocked: Customer location (${finalLat}, ${finalLng}) is outside Kumbakonam.`);
        return res.status(400).json({
          success: false,
          error: 'GEOFENCE_RESTRICTION',
          message: KUMBAKONAM_GEOFENCE.errorMessage
        });
      }
    } else {
      console.log(`⛔ Geofence Blocked: Missing or invalid customer coordinates (${customer_latitude}, ${customer_longitude}).`);
      return res.status(400).json({
        success: false,
        error: 'LOCATION_REQUIRED',
        message: 'Unable to verify your delivery location. Please enable GPS or select an address within 5 km of Kumbakonam Mahamaham Tank.'
      });
    }

    const orderId = await getNextSequence('order_id', 'ORD-', 4);
    const finalOtp = (cod_otp || (Math.floor(1000 + Math.random() * 9000))).toString();
    const parsedTip = Number(req.body.tip_amount);
    const finalTip = (req.body.tip_amount != null && !isNaN(parsedTip) && parsedTip >= 0)
      ? parsedTip
      : 0;
    const finalBudget = Number(budget) || 0;
    const finalQuantity = Math.max(1, parseInt(quantity, 10) || 1);

    const newOrder = new Order({
      order_id: orderId,
      user_id,
      customer_name: customer_name || 'Customer',
      customer_phone: customer_phone || '',
      delivery_address,
      item_name,
      quantity: finalQuantity,
      budget: finalBudget,
      item_total: finalBudget,
      tip_amount: finalTip,
      grand_total: finalBudget + finalTip,
      customer_latitude: finalLat,
      customer_longitude: finalLng,
      is_welcome_offer: isWelcomeOffer,
      is_test_order: isTestOrder,
      order_type: isWelcomeOffer ? 'welcome_offer' : (order_type || 'regular'),
      ...(cleanClientReqId ? { client_request_id: cleanClientReqId } : {}),
      status: 'pending',
      items: [
        {
          name: item_name,
          quantity: finalQuantity,
          price: finalQuantity > 0 ? (finalBudget / finalQuantity) : finalBudget,
          is_collected: false
        }
      ],
      cod_otp: finalOtp,
      bill_confirmed: false,
      bill_image_url: null,
      bill_images: [],
      declined_partners: [],
      timed_out_partners: [],
      assignment_history: []
    });

    // 2. Proximity-Based Delivery Partner Assignment:
    // For Welcome Offer: Algorithm searches around Kumbakonam Mahamaham Kulam Center (500m -> 1km -> 2km)
    // For Regular Orders: Algorithm searches relative to customer delivery coordinates
    const originLat = isWelcomeOffer ? MAHAMAHAM_KULAM_CENTER.latitude : newOrder.customer_latitude;
    const originLng = isWelcomeOffer ? MAHAMAHAM_KULAM_CENTER.longitude : newOrder.customer_longitude;

    let assignedPartner = null;
    let stats = null;
    try {
      const dispatchResult = await assignPartnerForNewOrder(newOrder, originLat, originLng);
      assignedPartner = dispatchResult.assignedPartner;
      stats = dispatchResult.partnerStats;
      await newOrder.save();
    } finally {
      if (assignedPartner && assignedPartner.partner_id) {
        releasePartnerReservation(assignedPartner.partner_id, newOrder.order_id);
      }
    }

    if (assignedPartner && assignedPartner.partner_id) {
      const blockState = await getPartnerAcceptBlockState(assignedPartner.partner_id, {
        excludeOrderId: newOrder.order_id
      });
      if (blockState.blocked) {
        console.log(`🛡️ [Cooldown Guard] Unassigning newly created Order #${newOrder.order_id} from ${assignedPartner.partner_id} (reason=${blockState.reason}, remaining=${blockState.cooldownRemainingSeconds}s)`);
        await Order.updateOne(
          { order_id: newOrder.order_id, status: 'pending', current_assigned_partner_id: assignedPartner.partner_id },
          { $set: { current_assigned_partner_id: null, assignment_expires_at: null } }
        );
        newOrder.current_assigned_partner_id = null;
        newOrder.assignment_expires_at = null;
        assignedPartner = null;
        emitOrderStatusUpdated(newOrder, { event: 'created' });
      } else {
        emitPartnerNewOrder(assignedPartner.partner_id, newOrder);
      }
    } else {
      emitOrderStatusUpdated(newOrder, { event: 'created' });
    }
    res.status(201).json({
      success: true,
      message: 'Order created successfully and routed to closest partner',
      assigned_partner_id: assignedPartner ? assignedPartner.partner_id : null,
      partner_stats: stats,
      order: newOrder
    });
  } catch (err) {
    if (err && err.code === 11000 && req.body && req.body.client_request_id) {
      try {
        const cleanId = req.body.client_request_id.toString().trim();
        const existingDup = await Order.findOne({ client_request_id: cleanId }).lean();
        if (existingDup) {
          return res.status(200).json({
            success: true,
            duplicate_prevented: true,
            message: 'Order already created',
            assigned_partner_id: existingDup.current_assigned_partner_id || existingDup.partner_id || null,
            order: existingDup
          });
        }
      } catch (_) {}
    }
    console.error('Error creating order:', err);
    res.status(500).json({ error: 'Failed to create order', details: err.message });
  }
});

// GET /api/order/pending - Delivery partners view available pending orders & active orders
router.get('/pending', async (req, res) => {
  try {
    const partnerId = req.query.partner_id ? req.query.partner_id.toString().trim() : null;
    const pendingThreshold = new Date(Date.now() - 24 * 60 * 60 * 1000); // 24 hours for pending orders in loop
    const cancelledThreshold = new Date(Date.now() - 30 * 60 * 1000);

    let query;
    let isTesterDp = false;
    let activeOrderCount = 0;
    let hasQueuedOrder = false;
    let canAcceptNewOrder = false;
    let cooldownRemainingSeconds = 0;
    let nextOrderAvailableAt = null;
    const MAX_ACTIVE_ORDERS = MAX_ACTIVE_ORDERS_PER_PARTNER || 3;
    const ACCEPT_COOLDOWN_MS = BATCH_ACCEPT_COOLDOWN_MS || 60 * 1000;
    const ACCEPT_COOLDOWN_SECONDS = Math.round(ACCEPT_COOLDOWN_MS / 1000);
    if (partnerId) {
      const partnerIdVariants = buildPartnerIdVariants(partnerId);
      const partnerPhoneVariants = buildPhoneVariants(partnerId);

      // 🛑 STRICT REQUIREMENT: Delivery partner must be registered and ONLINE
      const partnerDoc = await DeliveryPerson.findOne({
        $or: [
          { DP_id: { $in: partnerIdVariants } },
          { mobile_number: { $in: partnerPhoneVariants } }
        ]
      }).select('DP_id dp_status mobile_number').lean();
      isTesterDp = Boolean(
        (partnerDoc && isTesterPhone(partnerDoc.mobile_number)) ||
        isTesterPhone(partnerId)
      );
      const testOrderFilter = isTesterDp ? {} : { is_test_order: { $ne: true } };
      // Delivery partner's LiveLocation must not be explicitly offline
      const liveLoc = await LiveLocation.findOne({
        partner_id: { $in: partnerIdVariants }
      }).lean();

      // Delivery partner is strictly online only if DeliveryPerson.dp_status === 'online' AND LiveLocation is not offline
      const isPartnerOnline = Boolean(
        partnerDoc &&
        /^online$/i.test(partnerDoc.dp_status || '') &&
        (!liveLoc || liveLoc.is_online !== false)
      );
      const isLocationEligible = !liveLoc || liveLoc.is_online !== false;

      // Collect all exact partner ID formats for this partner (index-friendly $in list)
      const partnerMatchSet = new Set(partnerIdVariants);
      if (partnerDoc && partnerDoc.DP_id) {
        for (const v of buildPartnerIdVariants(partnerDoc.DP_id)) {
          partnerMatchSet.add(v);
        }
      }
      if (partnerDoc && partnerDoc.mobile_number) {
        for (const v of buildPhoneVariants(partnerDoc.mobile_number)) {
          partnerMatchSet.add(v);
        }
      }
      const partnerMatchList = Array.from(partnerMatchSet);

      // Check ALL active deliveries for this partner (no time cutoff so count matches ongoing orders exactly)
      const activePartnerOrders = await Order.find({
        partner_id: { $in: partnerMatchList },
        status: { $in: ['accepted', 'purchasing_food', 'bill_sent', 'picked_up', 'in_transit', 'queued_accepted'] }
      }).select('order_id status bill_confirmed accepted_at created_at').lean();

      activeOrderCount = activePartnerOrders.length;
      const hasLateStage = activePartnerOrders.some(
        o => ['bill_sent', 'picked_up', 'in_transit'].includes(o.status) || o.bill_confirmed === true
      );
      hasQueuedOrder = activePartnerOrders.some(o => o.status === 'queued_accepted');
      const primaryActiveOrders = activePartnerOrders.filter(o => o.status !== 'queued_accepted');
      const isPrimaryPreBill =
        primaryActiveOrders.length === 1 &&
        ['accepted', 'purchasing_food'].includes(primaryActiveOrders[0].status) &&
        primaryActiveOrders[0].bill_confirmed !== true;
      // Enforce 60-second cooldown gap after each accepted order (until 3 orders are accepted)
      if (activePartnerOrders.length >= 1 && activePartnerOrders.length < MAX_ACTIVE_ORDERS) {
        const lastAcceptedMs = activePartnerOrders.reduce((maxMs, o) => {
          const ts = o.accepted_at
            ? new Date(o.accepted_at).getTime()
            : (o.created_at ? new Date(o.created_at).getTime() : 0);
          return ts > maxMs ? ts : maxMs;
        }, 0);
        if (lastAcceptedMs > 0) {
          const cooldownEndMs = lastAcceptedMs + ACCEPT_COOLDOWN_MS;
          const nowMs = Date.now();
          if (nowMs < cooldownEndMs) {
            cooldownRemainingSeconds = Math.ceil((cooldownEndMs - nowMs) / 1000);
            nextOrderAvailableAt = new Date(cooldownEndMs).toISOString();
          }
        }
      }
      // Partner is eligible for stacked 2nd or 3rd order ONLY while total active < 3, primary order is pre-bill, and 60s cooldown finished
      const isBatchEligible =
        !hasLateStage &&
        activePartnerOrders.length >= 1 &&
        activePartnerOrders.length < MAX_ACTIVE_ORDERS &&
        isPrimaryPreBill &&
        cooldownRemainingSeconds <= 0;
      const isCompletelyFree = activePartnerOrders.length === 0;
      canAcceptNewOrder = (isCompletelyFree || isBatchEligible) && isPartnerOnline && isLocationEligible;

      // Refresh live heartbeat when an online partner (foreground OR background service) polls /pending
      if (isPartnerOnline && partnerDoc && partnerDoc.DP_id) {
        try {
          const canonicalId = partnerDoc.DP_id;
          const prevUpdatedAt = liveLoc && liveLoc.last_updated ? new Date(liveLoc.last_updated).getTime() : 0;
          const wasHeartbeatExpired = !liveLoc || liveLoc.is_online !== true || (Date.now() - prevUpdatedAt) > 45 * 1000;
          await LiveLocation.findOneAndUpdate(
            { partner_id: liveLoc ? liveLoc.partner_id : canonicalId },
            {
              $set: {
                is_online: true,
                status: activePartnerOrders.length > 0 ? 'delivering' : 'idle',
                last_updated: new Date()
              }
            },
            { upsert: true }
          );
          if (wasHeartbeatExpired && (isCompletelyFree || isBatchEligible)) {
            notifyWaitingCustomersThatPartnerIsAvailable({ partner_id: canonicalId }).catch(() => {});
          }
        } catch (_) {}
      }

      const orConditions = [
        // Ongoing accepted / queued active orders for this partner (always allow them to view and complete their ongoing orders)
        {
          partner_id: { $in: partnerMatchList },
          status: { $in: ['accepted', 'purchasing_food', 'bill_sent', 'picked_up', 'in_transit', 'queued_accepted'] },
          ...testOrderFilter
        }
      ];

      // 🛑 STRICT PROXIMITY SEQUENTIAL DISPATCH:
      // Offer pending order to partner ONLY if they are completely free OR eligible for a 2nd pre-bill stacked order!
      if (canAcceptNewOrder) {
        const pendingOrConditions = [
          { current_assigned_partner_id: { $in: partnerMatchList } }
        ];
        if (isCompletelyFree) {
          pendingOrConditions.push({ current_assigned_partner_id: null }, { current_assigned_partner_id: '' });
        }

        orConditions.unshift({
          status: 'pending',
          created_at: { $gte: pendingThreshold },
          $or: pendingOrConditions,
          declined_partners: { $nin: partnerMatchList },
          timed_out_partners: { $nin: partnerMatchList },
          ...testOrderFilter
        });
      }

      query = { $or: orConditions };
    } else {
      // If no partner_id is provided, DO NOT return pending or cancelled orders in `orders`
      query = { _id: null };
    }

    const orders = await Order.find(query)
      .select('-partner_profile_picture -bill_image_url -messages')
      .sort({ created_at: -1 })
      .limit(25)
      .lean();

    // Query recently cancelled orders explicitly to guarantee they are never missed
    const cancelledOrdersQuery = {
      status: 'cancelled',
      cancelled_at: { $gte: cancelledThreshold }
    };
    if (!isTesterDp) {
      cancelledOrdersQuery.is_test_order = { $ne: true };
    }
    const cancelledOrders = await Order.find(cancelledOrdersQuery)
      .select('order_id status cancel_reason cancelled_by cancelled_at partner_id')
      .sort({ cancelled_at: -1 })
      .limit(30)
      .lean();

    res.json({
      success: true,
      count: orders.length,
      active_order_count: activeOrderCount,
      max_active_orders: MAX_ACTIVE_ORDERS,
      has_queued_order: hasQueuedOrder,
      can_accept_new_order: canAcceptNewOrder,
      cooldown_remaining_seconds: cooldownRemainingSeconds,
      next_order_cooldown_seconds: ACCEPT_COOLDOWN_SECONDS,
      next_order_available_at: nextOrderAvailableAt,
      orders,
      cancelled_orders: cancelledOrders
    });
  } catch (err) {
    console.error('Error fetching pending orders:', err);
    res.status(500).json({ error: 'Failed to fetch pending orders' });
  }
});

// Helper to enrich any order document with real DeliveryPerson name, phone, photo & rating
async function enrichOrderWithPartner(orderObj, req) {
  if (!orderObj) return orderObj;
  const isAcceptedOrBeyond = orderObj.status && orderObj.status !== 'pending';
  if (!isAcceptedOrBeyond && !orderObj.partner_id) {
    return orderObj;
  }

  const host = req.get('host');
  const protocol = req.protocol;

  let dp = null;
  if (orderObj.partner_id) {
    try {
      dp = await DeliveryPerson.findOne({
        DP_id: { $in: buildPartnerIdVariants(orderObj.partner_id) }
      }).select('DP_id name mobile_number profile_picture').lean();
    } catch (_) { }
  }

  // If not matched, try LiveLocation
  if (!dp && isAcceptedOrBeyond) {
    try {
      const LiveLocation = require('../models/LiveLocation');
      const live = await LiveLocation.findOne({ order_id: orderObj.order_id, status: 'delivering' }).lean();
      if (live && live.partner_id) {
        dp = await DeliveryPerson.findOne({
          DP_id: { $in: buildPartnerIdVariants(live.partner_id) }
        }).select('DP_id name mobile_number profile_picture').lean();
      }
    } catch (_) { }
  }

  if (dp) {
    orderObj.partner_id = dp.DP_id;
    orderObj.partner_name = dp.name || orderObj.partner_name || 'Delivery Partner';
    orderObj.partner_phone = dp.mobile_number || orderObj.partner_phone || '';
    orderObj.partner_rating = "4.9";
    orderObj.partner_deliveries = 120;
    const rawPic = dp.profile_picture;
    const s3Photo = typeof rawPic === 'string' && rawPic.trim().startsWith('http')
      ? rawPic.trim()
      : null;
    const hasPhoto = Boolean(s3Photo || (rawPic && (Buffer.isBuffer(rawPic) ? rawPic.length > 0 : (typeof rawPic === 'string' ? rawPic.trim().length > 0 : (rawPic.buffer ? rawPic.buffer.length > 0 : true)))));
    const photoUrl = hasPhoto
      ? (s3Photo || `${protocol}://${host}/api/deliveryperson/photo/${dp.DP_id}`)
      : null;
    orderObj.partner_photo_url = photoUrl;
    orderObj.partner_profile_picture = photoUrl;
  } else if (orderObj.partner_id) {
    const existingS3 = typeof orderObj.partner_profile_picture === 'string' &&
      orderObj.partner_profile_picture.trim().startsWith('http') &&
      !orderObj.partner_profile_picture.includes('/api/deliveryperson/photo/')
      ? orderObj.partner_profile_picture.trim()
      : null;
    orderObj.partner_photo_url = existingS3;
    orderObj.partner_profile_picture = existingS3;
    orderObj.partner_rating = "4.9";
    orderObj.partner_deliveries = 120;
  }

  return orderObj;
}

// GET /api/order/active/:user_id - Customer gets current active order (with partner photo & details enrichment)
router.get('/active/:user_id', async (req, res) => {
  try {
    const rawUserId = (req.params.user_id || '').toString().trim();
    const targetOrderId = req.query.order_id ? req.query.order_id.toString().trim() : null;
    if (!rawUserId && !targetOrderId) return res.json({ success: true, order: null });

    let query;
    if (targetOrderId) {
      query = {
        order_id: targetOrderId,
        status: { $in: ['pending', 'accepted', 'queued_accepted', 'purchasing_food', 'bill_sent', 'picked_up', 'in_transit', 'delivered', 'completed'] }
      };
    } else {
      const phoneVariants = buildPhoneVariants(rawUserId);
      query = {
        $or: [
          { user_id: rawUserId },
          { customer_phone: { $in: phoneVariants.length > 0 ? phoneVariants : [rawUserId] } }
        ],
        status: { $in: ['pending', 'accepted', 'queued_accepted', 'purchasing_food', 'bill_sent', 'picked_up', 'in_transit'] }
      };
    }

    const activeOrder = await Order.findOne(query).sort({ created_at: -1 });

    if (!activeOrder) {
      return res.json({ success: true, order: null });
    }

    const orderObj = await enrichOrderWithPartner(activeOrder.toObject(), req);
    res.json({ success: true, order: orderObj });
  } catch (err) {
    console.error('Error fetching active order:', err);
    res.status(500).json({ error: 'Failed to fetch active order' });
  }
});

// POST /api/order/accept - Partner accepts an order
router.post('/accept', async (req, res) => {
  try {
    let { order_id, partner_id, partner_name, partner_phone } = req.body;
    if (!order_id) {
      return res.status(400).json({ error: 'order_id is required' });
    }
    partner_id = (partner_id || '').toString().trim();

    let actualPartnerName = (partner_name && partner_name !== 'Delivery Partner') ? partner_name.toString().trim() : null;
    let actualPartnerPhone = (partner_phone && partner_phone.toString().trim().length >= 10) ? partner_phone.toString().trim() : null;
    let resolvedPartnerId = partner_id;

    let partnerS3Photo = null;
    let partnerHasPhoto = false;
    if (partner_id || actualPartnerPhone) {
      try {
        const dpLookupOr = [];
        if (partner_id) {
          dpLookupOr.push({ DP_id: { $in: buildPartnerIdVariants(partner_id) } });
        }
        const mobileLookup = actualPartnerPhone || partner_id;
        if (mobileLookup) {
          dpLookupOr.push({ mobile_number: { $in: buildPhoneVariants(mobileLookup) } });
        }
        const dp = await DeliveryPerson.findOne({ $or: dpLookupOr })
          .select('DP_id name mobile_number profile_picture')
          .lean();

        if (dp) {
          resolvedPartnerId = dp.DP_id;
          actualPartnerName = dp.name || actualPartnerName;
          actualPartnerPhone = dp.mobile_number || actualPartnerPhone;
          const rawDpPic = dp.profile_picture;
          if (typeof rawDpPic === 'string' && rawDpPic.trim().startsWith('http')) {
            partnerS3Photo = rawDpPic.trim();
            partnerHasPhoto = true;
          } else if (rawDpPic && (Buffer.isBuffer(rawDpPic) ? rawDpPic.length > 0 : (typeof rawDpPic === 'string' ? rawDpPic.trim().length > 0 : (rawDpPic.buffer ? rawDpPic.buffer.length > 0 : true)))) {
            partnerHasPhoto = true;
          }
        }
      } catch (dpErr) {
        console.warn('DeliveryPerson lookup warning:', dpErr);
      }
    }

    if (!resolvedPartnerId) resolvedPartnerId = 'dp_001';
    if (!actualPartnerName) actualPartnerName = 'Delivery Partner';
    if (!actualPartnerPhone) actualPartnerPhone = '';

    const host = req.get('host');
    const protocol = req.protocol;
    const partnerPhotoUrl = partnerHasPhoto
      ? (partnerS3Photo || `${protocol}://${host}/api/deliveryperson/photo/${resolvedPartnerId}`)
      : null;

    // Check if order was cancelled before accepting
    const existing = await Order.findOne({
      order_id: { $in: buildOrderIdVariants(order_id) }
    });
    if (existing && existing.status === 'cancelled') {
      const isSystemTimeout = existing.cancelled_by === 'system_no_rider' ||
        (existing.cancel_reason && existing.cancel_reason.includes('busy with ongoing deliveries'));
      const isWithinGrace = existing.cancelled_at && (Date.now() - new Date(existing.cancelled_at).getTime() < 180000); // 3 minutes grace

      if (isSystemTimeout && isWithinGrace) {
        console.log(`🔄 [Order Accept] Order ${order_id} was auto-cancelled by system, but partner ${resolvedPartnerId} accepted within grace! Reviving order to accepted...`);
        existing.status = 'pending';
        existing.cancelled_at = null;
        existing.cancel_reason = null;
        existing.cancelled_by = null;
        await existing.save();
      } else {
        console.log(`⚠️ Order ${order_id} accept blocked: Order was already cancelled by customer: ${existing.cancel_reason}`);
        return res.status(400).json({
          success: false,
          error: 'ORDER_CANCELLED',
          cancelled: true,
          cancel_reason: existing.cancel_reason || 'Customer cancelled the order',
          cancelled_by: existing.cancelled_by || 'customer',
          message: `Order #${order_id} was cancelled by the customer. Reason: ${existing.cancel_reason || 'Customer cancelled the order'}`
        });
      }
    }

    // 🛑 TEST ORDER GUARD: Only whitelisted tester delivery partners may accept test orders
    if (existing && existing.is_test_order === true) {
      const isTesterDp = await isTesterPartner({
        partnerId: resolvedPartnerId,
        partnerPhone: actualPartnerPhone
      });
      if (!isTesterDp) {
        console.warn(`⚠️ Test Order ${order_id} accept blocked for non-tester partner ${resolvedPartnerId}`);
        return res.status(403).json({
          success: false,
          error: 'TEST_ORDER_RESTRICTED',
          message: 'This test order is restricted to authorized testing partners only.'
        });
      }
    }

    // 🛑 STRICT DISPATCH GUARD: Ensure only the currently assigned partner can accept
    if (existing && existing.status === 'pending' && existing.current_assigned_partner_id) {
      if (!partnerIdsMatch(existing.current_assigned_partner_id, resolvedPartnerId)) {
        console.warn(`⚠️ Order ${order_id} accept blocked: Assigned to ${existing.current_assigned_partner_id}, but accept attempted by ${resolvedPartnerId}`);
        return res.status(403).json({
          success: false,
          error: 'ORDER_ASSIGNED_TO_ANOTHER_PARTNER',
          message: 'This order is currently offered to the nearest delivery partner.'
        });
      }
    }

    // Collect all partner ID/phone variants so active order checks never miss any format
    const partnerVariantSet = new Set(buildPartnerIdVariants(resolvedPartnerId));
    if (partner_id) {
      for (const v of buildPartnerIdVariants(partner_id)) partnerVariantSet.add(v);
    }
    if (actualPartnerPhone) {
      for (const v of buildPhoneVariants(actualPartnerPhone)) partnerVariantSet.add(v);
    }
    const partnerVariantList = Array.from(partnerVariantSet);

    // Check if this partner already has active ongoing deliveries (orders other than this one)
    const isReacceptingSameOrder = Boolean(
      existing &&
      existing.partner_id &&
      partnerIdsMatch(existing.partner_id, resolvedPartnerId) &&
      ['accepted', 'purchasing_food', 'queued_accepted'].includes(existing.status)
    );

    const existingActiveOrders = await Order.find({
      partner_id: { $in: partnerVariantList },
      order_id: { $ne: order_id },
      status: { $in: ['accepted', 'purchasing_food', 'bill_sent', 'picked_up', 'in_transit', 'queued_accepted'] }
    }).sort({ created_at: -1 }).select('order_id status bill_confirmed accepted_at created_at').lean();

    const MAX_ACTIVE_ORDERS = MAX_ACTIVE_ORDERS_PER_PARTNER || 3;
    const ACCEPT_COOLDOWN_MS = BATCH_ACCEPT_COOLDOWN_MS || 60 * 1000;
    const ACCEPT_COOLDOWN_SECONDS = Math.round(ACCEPT_COOLDOWN_MS / 1000);
    let isNowAtMaxCapacity = false;
    if (!isReacceptingSameOrder) {
      const hasLateStageAlready = existingActiveOrders.some(
        o => ['bill_sent', 'picked_up', 'in_transit'].includes(o.status) || o.bill_confirmed === true
      );

      if (existingActiveOrders.length >= MAX_ACTIVE_ORDERS) {
        console.warn(`⚠️ Order ${order_id} accept blocked: Partner ${resolvedPartnerId} already has ${existingActiveOrders.length} active/queued orders.`);
        return res.status(400).json({
          success: false,
          error: 'MAX_ACTIVE_ORDERS_REACHED',
          message: 'You have already accepted 3 active orders. Please complete them before accepting a new order.'
        });
      }

      if (hasLateStageAlready) {
        console.warn(`⚠️ Order ${order_id} accept blocked: Partner ${resolvedPartnerId} already has a late-stage order in progress.`);
        return res.status(400).json({
          success: false,
          error: 'PARTNER_BUSY_LATE_STAGE',
          message: 'Please complete your current active delivery before accepting another order.'
        });
      }

      if (existingActiveOrders.length > 0 && existingActiveOrders.length < MAX_ACTIVE_ORDERS) {
        const lastAcceptedMs = existingActiveOrders.reduce((maxMs, o) => {
          const ts = o.accepted_at
            ? new Date(o.accepted_at).getTime()
            : (o.created_at ? new Date(o.created_at).getTime() : 0);
          return ts > maxMs ? ts : maxMs;
        }, 0);
        if (lastAcceptedMs > 0) {
          const cooldownEndMs = lastAcceptedMs + ACCEPT_COOLDOWN_MS;
          const nowMs = Date.now();
          if (nowMs < cooldownEndMs) {
            const remainingSec = Math.ceil((cooldownEndMs - nowMs) / 1000);
            console.warn(`⏳ Order ${order_id} accept blocked: Partner ${resolvedPartnerId} is in ${remainingSec}s cooldown.`);
            return res.status(400).json({
              success: false,
              error: 'ACCEPT_COOLDOWN_ACTIVE',
              cooldown_remaining_seconds: remainingSec,
              next_order_available_at: new Date(cooldownEndMs).toISOString(),
              message: `Please wait ${remainingSec}s before accepting the next order.`
            });
          }
        }
      }

      isNowAtMaxCapacity = existingActiveOrders.length + 1 >= MAX_ACTIVE_ORDERS;
    }

    const primaryActive = existingActiveOrders.find(o => o.status !== 'queued_accepted') || null;
    const existingActive = primaryActive || (existingActiveOrders.length > 0 ? existingActiveOrders[0] : null);
    const isBatchQueued = isReacceptingSameOrder
      ? existing.status === 'queued_accepted'
      : Boolean(existingActive);
    const targetStatus = isBatchQueued ? 'queued_accepted' : 'accepted';
    const queuedBehindId = isBatchQueued
      ? (isReacceptingSameOrder ? existing.queued_behind_order_id : existingActive.order_id)
      : null;

    if (isBatchQueued) {
      console.log(`📦 [Batch Accept] Partner ${resolvedPartnerId} accepted Order #${order_id} in QUEUED status behind active Order #${queuedBehindId}`);
    }

    const order = await Order.findOneAndUpdate(
      { order_id, status: { $in: ['pending', 'accepted', 'purchasing_food', 'queued_accepted'] } },
      {
        partner_id: resolvedPartnerId,
        partner_name: actualPartnerName,
        partner_phone: actualPartnerPhone,
        partner_profile_picture: partnerPhotoUrl,
        partner_photo_url: partnerPhotoUrl,
        status: targetStatus,
        queued_behind_order_id: queuedBehindId,
        is_batch_order: isBatchQueued,
        bill_confirmed: false,
        bill_image_url: null,
        bill_images: [],
        accepted_at: new Date(),
        current_assigned_partner_id: null,
        assignment_expires_at: null
      },
      { returnDocument: 'after' }
    );

    if (!order) {
      return res.status(400).json({
        success: false,
        error: 'ORDER_NOT_AVAILABLE',
        message: 'Order not found or has already been accepted by another delivery partner.'
      });
    }

    // Decrement active offer banner stock immediately when delivery partner accepts an offer order
    try {
      await decrementOfferStockForAcceptedOrder(Order, order.order_id);
    } catch (stockErr) {
      console.error('Error decrementing offer stock in accept:', stockErr.message);
    }

    // Update assignment history status to accepted
    if (order.assignment_history && order.assignment_history.length > 0) {
      for (let i = order.assignment_history.length - 1; i >= 0; i--) {
        if (partnerIdsMatch(order.assignment_history[i].partner_id, resolvedPartnerId)) {
          order.assignment_history[i].status = 'accepted';
          order.assignment_history[i].responded_at = new Date();
          break;
        }
      }
      await order.save();
    }

    // Update partner's LiveLocation in MongoDB for primary active order (don't overwrite if queued behind Order #1)
    if (!isBatchQueued) {
      try {
        const LiveLocation = require('../models/LiveLocation');
        await LiveLocation.updateMany(
          { partner_id: { $in: buildPartnerIdVariants(resolvedPartnerId) } },
          { status: 'delivering', order_id: order.order_id }
        );
      } catch (_) { }
    }

    // Save notification in DB for customer
    try {
      const Notification = require('../models/Notification');
      const { getNextSequence } = require('../models/Counter');
      const notifId = await getNextSequence('notification_id', 'NOTIF-', 4);
      await Notification.create({
        notification_id: notifId,
        recipient_id: order.user_id || 'customer',
        recipient_type: 'customer',
        order_id: order.order_id,
        title: isBatchQueued ? '🛵 Delivery Partner Assigned (Queued)!' : '🎉 Delivery Partner Assigned!',
        message: isBatchQueued
          ? `${actualPartnerName} has been assigned to your order #${order.order_id}. Please wait until their previous order is completed.`
          : `${actualPartnerName} has accepted your order #${order.order_id} and is heading to the store.`
      });
    } catch (notifErr) {
      console.error('Error saving accepted notification in DB:', notifErr.message);
    }

    const orderObj = await enrichOrderWithPartner(order.toObject(), req);
    emitOrderStatusUpdated(orderObj, { event: 'accepted' });

    // Immediately release any other pending orders still assigned to this partner
    // (because they either reached 3 active orders or entered the 60s accept cooldown)
    if (!isReacceptingSameOrder) {
      try {
        const leftoverPending = await Order.find({
          status: 'pending',
          order_id: { $ne: order.order_id },
          current_assigned_partner_id: { $in: partnerVariantList }
        });
        for (const pendingOrd of leftoverPending) {
          emitPartnerOrderUnassigned(resolvedPartnerId, {
            order_id: pendingOrd.order_id,
            reason: isNowAtMaxCapacity ? 'partner_full' : 'partner_cooldown'
          });
          let nextP = null;
          try {
            const isOffer = pendingOrd.is_welcome_offer === true || pendingOrd.order_type === 'welcome_offer';
            const rLat = isOffer ? MAHAMAHAM_KULAM_CENTER.latitude : pendingOrd.customer_latitude;
            const rLng = isOffer ? MAHAMAHAM_KULAM_CENTER.longitude : pendingOrd.customer_longitude;
            nextP = await assignNextClosestPartner(pendingOrd, rLat, rLng);
            await pendingOrd.save();
          } finally {
            if (nextP && nextP.partner_id) {
              releasePartnerReservation(nextP.partner_id, pendingOrd.order_id);
            }
          }
          if (nextP && nextP.partner_id) {
            emitPartnerNewOrder(nextP.partner_id, pendingOrd);
          }
        }
      } catch (leftoverErr) {
        console.warn('Error reassigning leftover pending orders after batch accept:', leftoverErr.message);
      }
    }

    const acceptedAtMs = order.accepted_at ? new Date(order.accepted_at).getTime() : Date.now();
    const nextOrderAvailableAt = !isNowAtMaxCapacity
      ? new Date(acceptedAtMs + ACCEPT_COOLDOWN_MS).toISOString()
      : null;

    res.json({
      success: true,
      message: 'Order accepted successfully',
      next_order_cooldown_seconds: ACCEPT_COOLDOWN_SECONDS,
      next_order_available_at: nextOrderAvailableAt,
      order: orderObj
    });
  } catch (err) {
    console.error('Error accepting order:', err);
    res.status(500).json({ error: 'Failed to accept order' });
  }
});

// POST /api/order/price-range/send - Delivery partner sends estimated price range acknowledgement to customer
router.post('/price-range/send', async (req, res) => {
  try {
    const { order_id, price_range } = req.body;
    if (!order_id || !price_range) {
      return res.status(400).json({ error: 'order_id and price_range are required' });
    }

    const rawId = order_id.toString().trim();
    const order = await Order.findOneAndUpdate(
      { order_id: { $in: buildOrderIdVariants(rawId) } },
      {
        price_range: price_range.toString().trim(),
        price_range_status: 'pending',
        price_range_sent_at: new Date()
      },
      { returnDocument: 'after' }
    );

    if (!order) {
      return res.status(404).json({ error: 'Order not found' });
    }

    const orderObj = await enrichOrderWithPartner(order.toObject(), req);
    emitOrderStatusUpdated(orderObj, { event: 'price_range_sent' });
    console.log(`💰 Price range "${price_range}" sent for order ${order.order_id} by partner`);
    res.json({ success: true, message: 'Price range sent to customer successfully', order: orderObj });
  } catch (err) {
    console.error('Error sending price range:', err);
    res.status(500).json({ error: 'Failed to send price range' });
  }
});

// POST /api/order/price-range/respond - Customer accepts, finds another partner, or stops order
router.post('/price-range/respond', async (req, res) => {
  try {
    const { order_id, action } = req.body; // action: 'accept' | 'find_another' | 'stop_order' | 'reject'
    if (!order_id || !action) {
      return res.status(400).json({ error: 'order_id and action are required' });
    }

    const rawId = order_id.toString().trim();
    const actionStr = action.toString().toLowerCase().trim();

    const order = await Order.findOne({
      order_id: { $in: buildOrderIdVariants(rawId) }
    });

    if (!order) {
      return res.status(404).json({ error: 'Order not found' });
    }

    // 1. Customer chooses: Find Another Delivery Partner
    if (actionStr === 'find_another' || actionStr === 'reassign') {
      const currentPartnerId = order.partner_id || order.current_assigned_partner_id;
      if (currentPartnerId) {
        if (!order.declined_partners) order.declined_partners = [];
        if (!isPartnerInList(currentPartnerId, order.declined_partners)) {
          order.declined_partners.push(currentPartnerId);
        }
        order.declined_by = currentPartnerId;
        order.decline_reason = 'Customer declined price range';

        // Free current partner's LiveLocation
        try {
          const LiveLocation = require('../models/LiveLocation');
          await LiveLocation.updateMany(
            { partner_id: currentPartnerId },
            { status: 'idle', order_id: null }
          );
        } catch (_) { }
      }

      order.partner_id = null;
      order.partner_name = null;
      order.partner_phone = null;
      order.partner_profile_picture = null;
      order.partner_photo_url = null;
      order.price_range = null;
      order.price_range_status = 'none';
      order.price_range_sent_at = null;
      order.accepted_at = null;
      order.status = 'pending';

      let nextPartner = null;
      try {
        nextPartner = await assignNextClosestPartner(
          order,
          order.customer_latitude,
          order.customer_longitude
        );
        await order.save();
      } finally {
        if (nextPartner && nextPartner.partner_id) {
          releasePartnerReservation(nextPartner.partner_id, order.order_id);
        }
      }

      if (currentPartnerId && (!nextPartner || !partnerIdsMatch(currentPartnerId, nextPartner.partner_id))) {
        emitPartnerOrderUnassigned(currentPartnerId, { order_id: order.order_id, reason: 'price_range_declined' });
      }
      if (nextPartner && nextPartner.partner_id) {
        const blockState = await getPartnerAcceptBlockState(nextPartner.partner_id, {
          excludeOrderId: order.order_id
        });
        if (blockState.blocked) {
          await Order.updateOne(
            { order_id: order.order_id, status: 'pending', current_assigned_partner_id: nextPartner.partner_id },
            { $set: { current_assigned_partner_id: null, assignment_expires_at: null } }
          );
          order.current_assigned_partner_id = null;
          order.assignment_expires_at = null;
          nextPartner = null;
          emitOrderStatusUpdated(order, { event: 'reassigned' });
        } else {
          emitPartnerNewOrder(nextPartner.partner_id, order);
        }
      } else {
        emitOrderStatusUpdated(order, { event: 'reassigned' });
      }

      console.log(`🔄 Customer requested another partner for order ${order.order_id}. Assigned to next closest partner: ${nextPartner ? nextPartner.partner_id : 'None available'}`);
      return res.json({
        success: true,
        message: 'Order moved to next nearest delivery partner',
        reassigned_to: nextPartner ? nextPartner.partner_id : null,
        order
      });
    }

    // 2. Customer chooses: Stop Order
    if (actionStr === 'stop_order' || actionStr === 'cancel') {
      const currentPartnerId = order.partner_id || order.current_assigned_partner_id;
      if (currentPartnerId) {
        try {
          const LiveLocation = require('../models/LiveLocation');
          await LiveLocation.updateMany(
            { partner_id: currentPartnerId },
            { status: 'idle', order_id: null }
          );
        } catch (_) { }
      }

      order.status = 'cancelled';
      order.cancel_reason = 'Cancelled by customer - Price range declined';
      order.cancelled_by = 'customer';
      order.cancelled_at = new Date();
      order.price_range_status = 'rejected';
      await order.save();

      emitPartnerOrderCancelled(currentPartnerId, order);

      if (currentPartnerId) {
        try {
          const Notification = require('../models/Notification');
          const notifId = await getNextSequence('notification_id', 'NOTIF-', 4);
          await Notification.create({
            notification_id: notifId,
            recipient_id: currentPartnerId,
            recipient_type: 'partner',
            order_id: order.order_id,
            title: '🚨 Order Cancelled by Customer',
            message: `Order #${order.order_id} was cancelled by customer. Reason: Price range declined`
          });
        } catch (notifErr) {
          console.error('Error saving cancel notification in DB:', notifErr.message);
        }
      }

      console.log(`❌ Order ${order.order_id} stopped by customer during price range acknowledgement`);
      return res.json({
        success: true,
        message: 'Order stopped and cancelled successfully',
        order
      });
    }

    // 3. Customer chooses: Accept — Lock delivery fee from partner's current GPS (hotel location) to customer
    const isAccepted = (actionStr === 'accept');
    order.price_range_status = isAccepted ? 'accepted' : 'rejected';
    order.price_range_accepted_at = new Date();

    if (isAccepted) {
      order.status = 'purchasing_food';

      // Delivery charges removed (FREE / ₹0); still capture hotel GPS distance if available
      order.delivery_fee = 0;
      order.delivery_fee_locked_at = new Date();
      order.grand_total = (order.item_total || 0) + (order.tip_amount || 0);
      try {
        const partnerId = order.partner_id || order.current_assigned_partner_id;
        if (partnerId) {
          const partnerLoc = await LiveLocation.findOne({ partner_id: partnerId }).lean();
          if (partnerLoc && partnerLoc.latitude != null && partnerLoc.longitude != null) {
            const pLat = Number(partnerLoc.latitude);
            const pLng = Number(partnerLoc.longitude);
            const cLat = Number(order.customer_latitude);
            const cLng = Number(order.customer_longitude);

            if (!isNaN(pLat) && !isNaN(pLng) && !isNaN(cLat) && !isNaN(cLng)) {
              const { calculateDistanceKm } = require('../services/orderDispatchService');
              order.delivery_fee_distance_km = calculateDistanceKm(pLat, pLng, cLat, cLng);
              order.partner_hotel_latitude = pLat;
              order.partner_hotel_longitude = pLng;
            }
          }
        }
      } catch (feeErr) {
        console.error('Hotel GPS snapshot error:', feeErr.message);
      }
    }

    await order.save();

    const orderObj = await enrichOrderWithPartner(order.toObject(), req);
    emitOrderStatusUpdated(orderObj, { event: 'price_range_responded' });
    console.log(`✅ Customer ${actionStr}ed price range for order ${order.order_id}`);
    res.json({ success: true, message: `Price range ${actionStr}ed successfully`, order: orderObj });
  } catch (err) {
    console.error('Error responding to price range:', err);
    res.status(500).json({ error: 'Failed to respond to price range' });
  }
});

// POST /api/order/checklist/update - Delivery partner updates items checklist in real-time
router.post('/checklist/update', async (req, res) => {
  try {
    const { order_id, items, item_added } = req.body;
    if (!order_id) {
      return res.status(400).json({ error: 'order_id is required' });
    }
    const rawId = order_id.toString().trim();
    const order = await Order.findOne({
      order_id: { $in: buildOrderIdVariants(rawId) }
    });
    if (!order) {
      return res.status(404).json({ error: 'Order not found' });
    }

    if (Array.isArray(items)) {
      order.items = items.map(it => ({
        name: (it.name || 'Food Item').toString(),
        hotel_name: (it.hotel_name || it.hotelName || it.hotel || '').toString().trim(),
        quantity: Math.max(1, parseInt(it.quantity) || 1),
        price: Math.max(0, parseFloat(it.price) || 0),
        is_collected: Boolean(it.is_collected ?? it.isCollected)
      }));
      const totalItemQty = order.items.reduce((sum, it) => sum + (it.quantity || 1), 0);
      const isOfferOrder =
        order.is_welcome_offer === true || order.order_type === 'welcome_offer';
      if (totalItemQty > 0 && !isOfferOrder) {
        order.quantity = totalItemQty;
      }
      if (item_added === true && !order.item_added_at) {
        order.item_added_at = new Date();
      }
      await order.save();
    } else if (item_added === true && !order.item_added_at) {
      order.item_added_at = new Date();
      await order.save();
    }

    const orderObj = await enrichOrderWithPartner(order.toObject(), req);
    emitOrderStatusUpdated(orderObj, { event: 'checklist_updated' });
    res.json({ success: true, message: 'Checklist updated successfully', items: order.items, order: orderObj });
  } catch (err) {
    console.error('Error updating checklist:', err);
    res.status(500).json({ error: 'Failed to update checklist', details: err.message });
  }
});

// POST /api/order/decline - Partner declines an incoming order; automatically forwards/reassigns to next closest partner
router.post('/decline', async (req, res) => {
  try {
    const { order_id, decline_reason, partner_id } = req.body;
    if (!order_id) {
      return res.status(400).json({ error: 'order_id is required' });
    }

    const rawOrderId = order_id.toString().trim();
    const order = await Order.findOne({ order_id: { $in: buildOrderIdVariants(rawOrderId) } });
    if (!order) return res.status(404).json({ error: 'Order not found' });

    if (order.status !== 'pending') {
      return res.json({
        success: true,
        message: `Order is not pending (current status: ${order.status})`,
        order
      });
    }

    const pId = (partner_id || 'DP001').toString().trim();
    // Collect ALL variants of this partner's ID so MongoDB $nin in /pending always excludes them immediately
    const declinedVariantSet = new Set(buildPartnerIdVariants(pId));
    declinedVariantSet.add(pId);
    if (order.current_assigned_partner_id && partnerIdsMatch(order.current_assigned_partner_id, pId)) {
      buildPartnerIdVariants(order.current_assigned_partner_id).forEach((v) => declinedVariantSet.add(v));
      declinedVariantSet.add(order.current_assigned_partner_id);
    }
    try {
      const dpDoc = await DeliveryPerson.findOne({
        $or: [
          { DP_id: { $in: buildPartnerIdVariants(pId) } },
          { mobile_number: { $in: buildPhoneVariants(pId) } }
        ]
      }).select('DP_id').lean();
      if (dpDoc && dpDoc.DP_id) {
        buildPartnerIdVariants(dpDoc.DP_id).forEach((v) => declinedVariantSet.add(v));
        declinedVariantSet.add(dpDoc.DP_id);
      }
    } catch (_) { }
    const declinedVariants = Array.from(declinedVariantSet).filter(Boolean);

    // Atomically persist decline & clear current_assigned_partner_id FIRST
    // so concurrent /pending polls or background reassignment can NEVER re-offer this order to this partner!
    const wasAssignedToDecliner = Boolean(
      order.current_assigned_partner_id && partnerIdsMatch(order.current_assigned_partner_id, pId)
    );
    const immediateUpdate = {
      $addToSet: { declined_partners: { $each: declinedVariants } },
      $set: {
        declined_by: pId,
        decline_reason: decline_reason || 'Partner declined',
        ...(wasAssignedToDecliner ? { current_assigned_partner_id: null, assignment_expires_at: null } : {})
      }
    };
    const updatedAfterDecline = await Order.findOneAndUpdate(
      { _id: order._id, status: 'pending' },
      immediateUpdate,
      { returnDocument: 'after' }
    );
    if (!updatedAfterDecline) {
      const fresh = await Order.findById(order._id).lean();
      return res.json({
        success: true,
        message: `Order is not pending (current status: ${fresh?.status || 'unknown'})`,
        order: fresh || order
      });
    }
    Object.assign(order, {
      declined_partners: updatedAfterDecline.declined_partners,
      declined_by: updatedAfterDecline.declined_by,
      decline_reason: updatedAfterDecline.decline_reason,
      current_assigned_partner_id: updatedAfterDecline.current_assigned_partner_id,
      assignment_expires_at: updatedAfterDecline.assignment_expires_at
    });
    // Notify partner socket immediately to dismiss any ringing alarm/popup
    emitPartnerOrderUnassigned(pId, { order_id: order.order_id, reason: 'declined' });

    // Mark current partner offer in history as declined
    if (order.assignment_history && order.assignment_history.length > 0) {
      for (let i = order.assignment_history.length - 1; i >= 0; i--) {
        if (partnerIdsMatch(order.assignment_history[i].partner_id, pId) && order.assignment_history[i].status === 'offered') {
          order.assignment_history[i].status = 'declined';
          order.assignment_history[i].responded_at = new Date();
          order.assignment_history[i].decline_reason = decline_reason || 'Declined by partner';
          break;
        }
      }
    }

    // Immediately route and reassign to the next closest available partner to CUSTOMER LOCATION
    let nextPartner = null;
    try {
      nextPartner = await assignNextClosestPartner(order, order.customer_latitude, order.customer_longitude);
      if (!nextPartner) {
        let cancelReasonCode = 'no_partner_available';
        try {
          const stats = await getPartnerAvailabilityStats({
            onlyTesterPartners: order.is_test_order === true
          });
          if (stats.zero_online) cancelReasonCode = 'zero_online';
          else if (stats.all_busy) cancelReasonCode = 'all_busy';
        } catch (_) {}

        console.log(`🛑 [Order Dispatch] Order ${order_id}: All available partners declined (${cancelReasonCode}). Auto-cancelling...`);
        order.status = 'cancelled';
        order.cancel_reason = cancelReasonCode;
        order.current_assigned_partner_id = null;
        order.assignment_expires_at = null;
        order.cancelled_at = new Date();
        order.cancelled_by = 'system_no_partner';

        // Save DB notification for customer when all partners declined / none available
        if (order.user_id) {
          try {
            const Notification = require('../models/Notification');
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
            console.warn(`Error saving no-partner notification on decline for ${order_id}:`, nErr.message);
          }
        }

        // Auto-register waiting customer only for real (non-test) orders (once per order_id)
        if (!order.is_test_order) {
          try {
            const WaitingCustomer = require('../models/WaitingCustomer');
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
              console.log(`📝 [Order Dispatch] Auto-registered waiting customer for order ${order_id}`);
            }
          } catch (wErr) {
            console.warn(`Error auto-registering waiting customer on decline for order ${order_id}:`, wErr.message);
          }
        }
      }
      const finalReassignSet = {
        current_assigned_partner_id: order.current_assigned_partner_id,
        assignment_expires_at: order.assignment_expires_at,
        assignment_history: order.assignment_history || []
      };
      if (order.status === 'cancelled') {
        Object.assign(finalReassignSet, {
          status: 'cancelled',
          cancel_reason: order.cancel_reason,
          cancelled_at: order.cancelled_at,
          cancelled_by: order.cancelled_by
        });
      }
      await Order.findOneAndUpdate(
        { _id: order._id, status: 'pending' },
        {
          $set: finalReassignSet,
          $addToSet: { declined_partners: { $each: declinedVariants } }
        },
        { returnDocument: 'after' }
      );
    } finally {
      if (nextPartner && nextPartner.partner_id) {
        releasePartnerReservation(nextPartner.partner_id, order.order_id);
      }
    }

    if (nextPartner && nextPartner.partner_id) {
      const blockState = await getPartnerAcceptBlockState(nextPartner.partner_id, {
        excludeOrderId: order.order_id
      });
      if (blockState.blocked) {
        await Order.updateOne(
          { order_id: order.order_id, status: 'pending', current_assigned_partner_id: nextPartner.partner_id },
          { $set: { current_assigned_partner_id: null, assignment_expires_at: null } }
        );
        order.current_assigned_partner_id = null;
        order.assignment_expires_at = null;
        nextPartner = null;
      } else {
        emitPartnerNewOrder(nextPartner.partner_id, order);
      }
    } else if (order.status === 'cancelled') {
      emitOrderStatusUpdated(order, { event: 'cancelled' });
    }

    console.log(`🚴 Order ${order_id} declined by ${pId}. Next assignment: ${nextPartner ? nextPartner.partner_id : 'No partners available (order cancelled)'}`);

    res.json({
      success: true,
      message: nextPartner ? 'Order declined successfully and routed to next closest partner' : 'All available delivery partners declined. No delivery partners available right now.',
      reassigned_to: nextPartner ? nextPartner.partner_id : null,
      order
    });
  } catch (err) {
    console.error('Error declining order:', err);
    res.status(500).json({ error: 'Failed to decline order' });
  }
});

// POST /api/order/update-status - Update order lifecycle status
router.post('/update-status', async (req, res) => {
  try {
    const { order_id, status, grand_total, tip_amount, item_total, cod_otp, payment_method, payment_status, partner_id, partner_name, partner_phone, partner_profile_picture } = req.body;
    const updateData = {};
    if (status) updateData.status = status;
    if (status === 'picked_up') updateData.picked_up_at = new Date();
    if (status === 'delivered' || status === 'completed') updateData.delivered_at = new Date();
    if (grand_total !== undefined) updateData.grand_total = Number(grand_total);
    if (tip_amount !== undefined) updateData.tip_amount = Number(tip_amount);
    if (item_total !== undefined) updateData.item_total = Number(item_total);
    if (cod_otp) updateData.cod_otp = cod_otp;
    if (payment_method) updateData.payment_method = payment_method;
    if (payment_status) updateData.payment_status = payment_status;
    if (partner_id) updateData.partner_id = partner_id;
    if (partner_name && partner_name !== 'Delivery Partner') updateData.partner_name = partner_name;
    if (partner_phone) updateData.partner_phone = partner_phone;
    if (partner_profile_picture) updateData.partner_profile_picture = partner_profile_picture;

    const existing = await Order.findOne({ order_id: { $in: buildOrderIdVariants(order_id) } });
    if (!existing) return res.status(404).json({ error: 'Order not found' });
    if ((status === 'accepted' || status === 'queued_accepted') && !existing.accepted_at) {
      updateData.accepted_at = new Date();
    }
    if (existing.status === 'cancelled') {
      return res.status(400).json({
        error: 'ORDER_CANCELLED',
        cancelled: true,
        cancel_reason: existing.cancel_reason || 'Order was cancelled by customer',
        message: 'Order was cancelled by customer'
      });
    }

    const isDeliveredTransition = status === 'delivered' || status === 'completed';
    const wasAlreadyDelivered = existing.status === 'delivered' || existing.status === 'completed';

    // Idempotent guard: avoid duplicate DB writes, notifications, stock decrements, and emits on retry
    if (isDeliveredTransition && wasAlreadyDelivered) {
      return res.json({ success: true, already_delivered: true, order: existing });
    }

    const order = await Order.findOneAndUpdate(
      { order_id: existing.order_id, status: { $ne: 'cancelled' } },
      updateData,
      { returnDocument: 'after' }
    );

    if (!order) return res.status(404).json({ error: 'Order not found or was cancelled' });

    if (isDeliveredTransition) {
      // Emit socket + FCM and respond immediately so peak-time secondary DB writes cannot delay customer completion
      emitOrderStatusUpdated(order, { event: 'delivered' });
      res.json({ success: true, order });

      setImmediate(async () => {
        try {
          await decrementOfferStockForAcceptedOrder(Order, order.order_id);
        } catch (stockErr) {
          console.error('Error decrementing offer stock in update-status:', stockErr.message);
        }
        try {
          const nextActiveOrder = await activateNextQueuedOrder(order.partner_id, order.order_id);
          if (nextActiveOrder) {
            emitOrderStatusUpdated(nextActiveOrder, { event: 'queued_activated' });
          } else {
            const remainingQueued = order.partner_id
              ? await Order.countDocuments({
                  partner_id: { $in: buildPartnerIdVariants(order.partner_id) },
                  status: 'queued_accepted'
                })
              : 0;
            if (remainingQueued === 0) {
              const LiveLocation = require('../models/LiveLocation');
              if (order.partner_id) {
                await LiveLocation.updateMany(
                  { partner_id: order.partner_id },
                  { status: 'idle', order_id: null, last_updated: new Date() }
                );
              }
              notifyWaitingCustomersThatPartnerIsAvailable({ partner_id: order.partner_id }).catch(e => console.warn('Notification trigger warn:', e.message));
            } else if (remainingQueued >= 2) {
              emitOrderStatusUpdated(order, { event: 'queued_choice_required', skipFcm: true });
            }
          }
          const Notification = require('../models/Notification');
          if (order.user_id) {
            const notifIdCust = await getNextSequence('notification_id', 'NOTIF-', 4);
            await Notification.create({
              notification_id: notifIdCust,
              recipient_id: order.user_id,
              recipient_type: 'customer',
              order_id: order.order_id,
              title: '🎉 Order Delivered!',
              message: `Your order #${order.order_id} has been delivered successfully. Enjoy your food! Thank you for ordering with GETMYE.`
            });
          }
          if (order.partner_id) {
            const notifIdPartner = await getNextSequence('notification_id', 'NOTIF-', 4);
            await Notification.create({
              notification_id: notifIdPartner,
              recipient_id: order.partner_id,
              recipient_type: 'partner',
              order_id: order.order_id,
              title: '✅ Delivery Completed!',
              message: `Great job! Order #${order.order_id} has been delivered successfully.`
            });
          }
        } catch (notifErr) {
          console.error('Error creating delivered notifications in update-status:', notifErr.message);
        }
      });
      return;
    }

    if (status === 'accepted' || status === 'queued_accepted') {
      try {
        await decrementOfferStockForAcceptedOrder(Order, order.order_id);
      } catch (stockErr) {
        console.error('Error decrementing offer stock in update-status:', stockErr.message);
      }
    }

    emitOrderStatusUpdated(order, { event: status || 'status_updated' });
    res.json({ success: true, order });
  } catch (err) {
    console.error('Error updating order status:', err);
    res.status(500).json({ error: 'Failed to update status' });
  }
});

// POST /api/order/verify-delivery-otp - Partner enters customer OTP (COD or Online) to complete delivery
router.post('/verify-delivery-otp', async (req, res) => {
  try {
    const { order_id, entered_otp, payment_method } = req.body;
    if (!order_id || !entered_otp) {
      return res.status(400).json({ error: 'order_id and entered_otp are required' });
    }

    const existing = await Order.findOne({ order_id: { $in: buildOrderIdVariants(order_id) } })
      .select('-messages -assignment_history')
      .lean();
    if (!existing) {
      return res.status(404).json({ error: 'Order not found' });
    }

    if (existing.status === 'cancelled') {
      return res.status(400).json({
        success: false,
        cancelled: true,
        error: 'ORDER_CANCELLED',
        message: existing.cancel_reason || 'Order was cancelled by customer'
      });
    }

    // Idempotent guard: if already delivered (e.g. client retry after slow response), return 200 without duplicating side effects
    if (existing.status === 'delivered' || existing.status === 'completed') {
      emitOrderStatusUpdated(existing, { event: 'delivered', skipFcm: true });
      return res.json({ success: true, already_delivered: true, message: 'Order already delivered.', order: existing });
    }

    if (existing.cod_otp && existing.cod_otp.toString().trim() !== entered_otp.toString().trim()) {
      return res.status(400).json({ success: false, error: 'Incorrect delivery OTP' });
    }

    const updateSet = {
      status: 'delivered',
      delivered_at: new Date(),
      payment_status: 'success'
    };
    if (payment_method && (!existing.payment_method || existing.payment_method === 'Pending')) {
      updateSet.payment_method = payment_method;
    }

    // Atomic update avoids full-document Mongoose validation & dirty diff overhead
    const order = await Order.findOneAndUpdate(
      { _id: existing._id, status: { $nin: ['delivered', 'completed', 'cancelled'] } },
      { $set: updateSet },
      { returnDocument: 'after', projection: '-messages -assignment_history' }
    ).lean();

    if (!order) {
      const latest = await Order.findById(existing._id).select('-messages -assignment_history').lean();
      if (latest && (latest.status === 'delivered' || latest.status === 'completed')) {
        emitOrderStatusUpdated(latest, { event: 'delivered', skipFcm: true });
        return res.json({ success: true, already_delivered: true, message: 'Order already delivered.', order: latest });
      }
      return res.status(400).json({ success: false, cancelled: true, error: 'ORDER_CANCELLED', message: 'Order was cancelled.' });
    }

    // Emit socket + FCM and respond immediately so customer sees completion instantly even during peak load
    emitOrderStatusUpdated(order, { event: 'delivered' });
    res.json({ success: true, message: 'OTP verified successfully! Order delivered.', order });

    // Run secondary side effects non-blocking in the background
    setImmediate(async () => {
      try {
        await decrementOfferStockForAcceptedOrder(Order, order.order_id);
      } catch (stockErr) {
        console.error('Error decrementing offer stock in verify-delivery-otp:', stockErr.message);
      }

      try {
        const nextActiveOrder = await activateNextQueuedOrder(order.partner_id, order.order_id);
        if (nextActiveOrder) {
          emitOrderStatusUpdated(nextActiveOrder, { event: 'queued_activated' });
        } else {
          const remainingQueued = order.partner_id
            ? await Order.countDocuments({
                partner_id: { $in: buildPartnerIdVariants(order.partner_id) },
                status: 'queued_accepted'
              })
            : 0;
          if (remainingQueued === 0) {
            if (order.partner_id) {
              const LiveLocation = require('../models/LiveLocation');
              await LiveLocation.updateMany(
                { partner_id: { $in: buildPartnerIdVariants(order.partner_id) } },
                { status: 'idle', order_id: null, last_updated: new Date() }
              );
            }
            notifyWaitingCustomersThatPartnerIsAvailable({ partner_id: order.partner_id }).catch(e => console.warn('Notification trigger warn:', e.message));
          } else if (remainingQueued >= 2) {
            emitOrderStatusUpdated(order, { event: 'queued_choice_required', skipFcm: true });
          }
        }
      } catch (_) { }

      try {
        const Notification = require('../models/Notification');
        if (order.user_id) {
          const notifIdCust = await getNextSequence('notification_id', 'NOTIF-', 4);
          await Notification.create({
            notification_id: notifIdCust,
            recipient_id: order.user_id,
            recipient_type: 'customer',
            order_id: order.order_id,
            title: '🎉 Order Delivered!',
            message: `Your order #${order.order_id} has been delivered successfully. Enjoy your food! Thank you for ordering with GETMYE.`
          });
        }
        if (order.partner_id) {
          const notifIdPartner = await getNextSequence('notification_id', 'NOTIF-', 4);
          await Notification.create({
            notification_id: notifIdPartner,
            recipient_id: order.partner_id,
            recipient_type: 'partner',
            order_id: order.order_id,
            title: '✅ Delivery Completed!',
            message: `Great job! Order #${order.order_id} has been delivered successfully.`
          });
        }
      } catch (notifErr) {
        console.error('Error saving delivered notification in DB:', notifErr.message);
      }
    });
  } catch (err) {
    console.error('Error verifying delivery OTP:', err);
    res.status(500).json({ error: 'Failed to verify OTP' });
  }
});

// POST /api/order/activate-queued - Partner chooses which queued order (e.g. Order #2 or #3) continues as main active order
router.post('/activate-queued', async (req, res) => {
  try {
    const { partner_id, order_id } = req.body;
    if (!partner_id || !order_id) {
      return res.status(400).json({ error: 'partner_id and order_id are required' });
    }

    const partnerVariants = buildPartnerIdVariants(partner_id);
    const activePrimary = await Order.findOne({
      partner_id: { $in: partnerVariants },
      status: { $in: ['accepted', 'purchasing_food', 'bill_sent', 'picked_up', 'in_transit'] }
    }).select('order_id status').lean();

    if (activePrimary) {
      return res.status(400).json({
        success: false,
        error: 'PRIMARY_ACTIVE',
        active_order_id: activePrimary.order_id,
        message: `Please complete active Order #${activePrimary.order_id} first.`
      });
    }

    const queuedOrder = await Order.findOne({
      order_id: { $in: buildOrderIdVariants(order_id) },
      partner_id: { $in: partnerVariants },
      status: 'queued_accepted'
    });

    if (!queuedOrder) {
      return res.status(404).json({
        success: false,
        error: 'Queued order not found or already activated'
      });
    }

    const promoted = await promoteQueuedOrder(queuedOrder, partner_id);
    emitOrderStatusUpdated(promoted, { event: 'queued_activated' });

    res.json({
      success: true,
      message: `Order #${promoted.order_id} is now your active order.`,
      order: promoted
    });
  } catch (err) {
    console.error('Error activating chosen queued order:', err);
    res.status(500).json({ error: 'Failed to activate selected queued order' });
  }
});

// GET /api/order/user/:user_id - Get paginated orders for a customer (order history)
router.get('/user/:user_id', async (req, res) => {
  try {
    const page = parseInt(req.query.page) || 1;
    const limit = parseInt(req.query.limit) || 20;
    const skip = (page - 1) * limit;

    const query = { user_id: req.params.user_id };
    const orders = await Order.find(query)
      .sort({ created_at: -1 })
      .skip(skip)
      .limit(limit)
      .lean();
    const total = await Order.countDocuments(query);
    res.json({ success: true, page, limit, total, count: orders.length, orders });
  } catch (err) {
    console.error('Error fetching customer orders:', err);
    res.status(500).json({ error: 'Failed to fetch customer orders' });
  }
});

// GET /api/order/daily-offer-status/:user_id - Daily 12:00 AM IST offer eligibility + live stock
router.get('/daily-offer-status/:user_id', async (req, res) => {
  try {
    const userId = req.params.user_id;
    const mobile = req.query.mobile || '';
    const daily = await hasCustomerCompletedOrderToday(Order, userId, mobile);
    const activeBanner = await getActiveOfferBannerForToday();

    res.json({
      success: true,
      has_claimed_today: daily.hasCompletedToday,
      ist_date: daily.dateKey,
      seconds_until_midnight_ist: daily.secondsUntilMidnightIst,
      completed_order_id: daily.completedOrderId,
      stock_date: activeBanner ? (activeBanner.stock_date || daily.dateKey) : daily.dateKey,
      stock_remaining: activeBanner ? Math.max(0, Number(activeBanner.stock_remaining) || 0) : null,
      total_stock: activeBanner ? Math.max(0, Number(activeBanner.total_stock) || 0) : null
    });
  } catch (err) {
    console.error('Error checking daily offer status:', err);
    res.status(500).json({ success: false, error: 'Failed to check daily offer status' });
  }
});

// POST /api/order/arrived-at-location - Delivery partner arrives at customer location (starts 5-minute wait timer)
router.post('/arrived-at-location', async (req, res) => {
  try {
    const { order_id, partner_id } = req.body;
    if (!order_id) {
      return res.status(400).json({ error: 'order_id is required' });
    }

    const orderIdStr = order_id.toString().trim();
    let order = await Order.findOne({
      order_id: { $in: buildOrderIdVariants(orderIdStr) }
    });

    if (!order) return res.status(404).json({ error: 'Order not found' });

    // Record arrival timestamp if not already recorded
    if (!order.arrived_at_customer_at) {
      order.arrived_at_customer_at = new Date();
      await order.save();
      emitOrderStatusUpdated(order, { event: 'arrived_at_location' });
      console.log(`📍 Delivery partner ${partner_id || order.partner_id} arrived at customer location for order #${order.order_id} at ${order.arrived_at_customer_at}`);
    }

    const elapsedMs = Date.now() - new Date(order.arrived_at_customer_at).getTime();
    const CUSTOMER_WAIT_MINUTES = parseInt(process.env.CUSTOMER_WAIT_MINUTES || '5', 10);
    const requiredMs = CUSTOMER_WAIT_MINUTES * 60 * 1000; // wait duration (5 minutes)
    const remainingSec = Math.max(0, Math.ceil((requiredMs - elapsedMs) / 1000));
    const canCancel = remainingSec === 0;

    res.json({
      success: true,
      order_id: order.order_id,
      arrived_at: order.arrived_at_customer_at,
      can_cancel: canCancel,
      seconds_remaining: remainingSec,
      elapsed_seconds: Math.floor(elapsedMs / 1000)
    });
  } catch (err) {
    console.error('Error marking arrival at customer location:', err);
    res.status(500).json({ error: 'Failed to record arrival time: ' + err.message });
  }
});

// POST /api/order/cancel - Customer or delivery partner cancels an active order
router.post('/cancel', async (req, res) => {
  try {
    const { order_id, cancel_reason, cancelled_by } = req.body;
    if (!order_id) {
      return res.status(400).json({ error: 'order_id is required' });
    }

    const defaultReason = cancelled_by === 'partner'
      ? 'Customer unavailable'
      : 'Cancelled by customer';

    const orderIdStr = order_id.toString().trim();
    const existing = await Order.findOne({
      order_id: { $in: buildOrderIdVariants(orderIdStr) }
    });

    if (!existing) return res.status(404).json({ error: 'Order not found' });

    if (existing.status === 'delivered' || existing.status === 'completed') {
      return res.status(400).json({ error: 'Order is already delivered and cannot be cancelled.' });
    }
    if (existing.status === 'cancelled') {
      return res.json({ success: true, message: 'Order is already cancelled', order: existing });
    }

    // Protect already-accepted/in-progress orders from system_no_partner auto-cancel race conditions
    const isSystemNoPartnerCancel =
      cancelled_by === 'system_no_partner' ||
      ['all_busy', 'zero_online', 'no_partner_available'].includes((cancel_reason || '').toString().trim().toLowerCase());
    if (isSystemNoPartnerCancel && (existing.status !== 'pending' || Boolean(existing.partner_id))) {
      console.log(`🛡️ Blocked system_no_partner auto-cancel for already accepted Order ${existing.order_id} (status=${existing.status}, partner=${existing.partner_id})`);
      return res.status(200).json({
        success: false,
        already_accepted: true,
        error: 'ORDER_ALREADY_ACCEPTED',
        message: 'Order has already been accepted by a delivery partner.',
        order: existing
      });
    }

    // Backend validation: Delivery partner can cancel immediately during normal-order price acknowledgement (pre-bill),
    // OR after waiting required minutes at customer location (default 5 minutes).
    const CUSTOMER_WAIT_MINUTES = parseInt(process.env.CUSTOMER_WAIT_MINUTES || '5', 10);
    const isWelcomeOfferOrder =
      existing.is_welcome_offer === true ||
      (existing.order_type || '').toString().toLowerCase().trim() === 'welcome_offer';
    const isAckStagePartnerCancel =
      cancelled_by === 'partner' &&
      !isWelcomeOfferOrder &&
      ['accepted', 'purchasing_food'].includes(existing.status) &&
      existing.bill_confirmed !== true &&
      !existing.arrived_at_customer_at;

    if (cancelled_by === 'partner' && !isAckStagePartnerCancel) {
      const requiredMs = CUSTOMER_WAIT_MINUTES * 60 * 1000;

      if (!existing.arrived_at_customer_at) {
        return res.status(400).json({
          error: `Delivery partner must wait at customer location for ${CUSTOMER_WAIT_MINUTES} minutes before cancelling.`,
          can_cancel: false,
          seconds_remaining: CUSTOMER_WAIT_MINUTES * 60
        });
      }

      const elapsedMs = Date.now() - new Date(existing.arrived_at_customer_at).getTime();
      if (elapsedMs < requiredMs) {
        const remainingSec = Math.ceil((requiredMs - elapsedMs) / 1000);
        const remainingMins = Math.ceil(remainingSec / 60);
        console.log(`⚠️ Partner cancel rejected: ${remainingSec}s remaining of ${CUSTOMER_WAIT_MINUTES}m timer for order ${order_id}`);
        return res.status(400).json({
          error: `Cannot cancel yet. Customer waiting time remaining: ${remainingMins} minute(s).`,
          can_cancel: false,
          seconds_remaining: remainingSec
        });
      }
    }

    const assignedPartnerBeforeClear = existing.current_assigned_partner_id;
    existing.status = 'cancelled';
    existing.cancel_reason = cancel_reason || defaultReason;
    existing.cancelled_by = cancelled_by || 'customer';
    existing.cancelled_at = new Date();
    existing.current_assigned_partner_id = null;
    existing.assignment_expires_at = null;
    await existing.save();

    try {
      await restoreOfferStockForCancelledOrder(Order, existing.order_id);
    } catch (stockErr) {
      console.error('Error restoring offer stock on cancel:', stockErr.message);
    }

    console.log(`❌ Order ${order_id} cancelled by ${cancelled_by || 'customer'}: ${cancel_reason || defaultReason}`);

    // Free the delivery partner or activate their next queued order
    try {
      const partnerIdToFree = existing.partner_id || (cancelled_by !== 'system_no_partner' ? assignedPartnerBeforeClear : null);
      if (partnerIdToFree) {
        const activatedNext = await activateNextQueuedOrder(partnerIdToFree, existing.order_id);
        if (activatedNext) {
          emitOrderStatusUpdated(activatedNext, { event: 'queued_activated' });
        } else {
          const stillHasPrimary = await Order.exists({
            partner_id: { $in: buildPartnerIdVariants(partnerIdToFree) },
            order_id: { $ne: existing.order_id },
            status: { $in: ['accepted', 'purchasing_food', 'bill_sent', 'picked_up', 'in_transit'] }
          });
          if (!stillHasPrimary) {
            const LiveLocation = require('../models/LiveLocation');
            await LiveLocation.updateMany(
              { partner_id: partnerIdToFree, is_online: true },
              { status: 'idle', order_id: null, last_updated: new Date() }
            );
            if (cancelled_by !== 'system_no_partner') {
              notifyWaitingCustomersThatPartnerIsAvailable({ partner_id: partnerIdToFree }).catch(e => console.warn('Cancel notify trigger warn:', e.message));
            }
          }
        }
      }
    } catch (freeErr) {
      console.warn('Error releasing partner on cancel:', freeErr.message);
    }

    // Create notification in DB for customer if cancelled by partner
    try {
      const Notification = require('../models/Notification');
      if (cancelled_by === 'partner' && existing.user_id) {
        const notifId = await getNextSequence('notification_id', 'NOTIF-', 4);
        await Notification.create({
          notification_id: notifId,
          recipient_id: existing.user_id,
          recipient_type: 'customer',
          order_id: existing.order_id,
          title: isAckStagePartnerCancel
            ? '🚨 Order Cancelled by Delivery Partner'
            : '🚨 Order Cancelled: Customer Unavailable',
          message: isAckStagePartnerCancel
            ? `Order #${existing.order_id} was cancelled by the delivery partner. Reason: ${existing.cancel_reason}`
            : `Delivery partner waited ${CUSTOMER_WAIT_MINUTES} minutes at delivery location. Order #${existing.order_id} was cancelled because customer was unavailable.`
        });
      } else if (cancelled_by === 'system_no_partner' && existing.user_id) {
        const reasonLower = (existing.cancel_reason || '').toString().toLowerCase();
        const isAllBusy = reasonLower.includes('busy');
        const notifId = await getNextSequence('notification_id', 'NOTIF-', 4);
        await Notification.create({
          notification_id: notifId,
          recipient_id: existing.user_id,
          recipient_type: 'customer',
          order_id: existing.order_id,
          type: 'no_partner_available',
          title: isAllBusy ? 'All Delivery Partners Busy' : 'No Delivery Partners Available Now',
          message: reasonLower.includes('zero_online')
            ? 'No delivery partners are currently online in your area. We will notify you as soon as a delivery partner becomes available.'
            : (isAllBusy
              ? 'All our delivery partners are currently busy with ongoing deliveries. We will notify you as soon as a delivery partner becomes available.'
              : 'None of our delivery partners were able to accept your order right now. We will notify you as soon as a delivery partner becomes available.')
        });
      } else if (cancelled_by !== 'system_no_partner') {
        const targetPartner = existing.partner_id || assignedPartnerBeforeClear;
        if (targetPartner) {
          const notifId = await getNextSequence('notification_id', 'NOTIF-', 4);
          await Notification.create({
            notification_id: notifId,
            recipient_id: targetPartner,
            recipient_type: 'partner',
            order_id: existing.order_id,
            title: '🚨 Order Cancelled by Customer',
            message: `Order #${existing.order_id} was cancelled by customer. Reason: ${cancel_reason || defaultReason}`
          });
        }
      }
    } catch (notifErr) {
      console.error('Error saving cancel notification in DB:', notifErr.message);
    }

    const primaryPartner = existing.partner_id || (cancelled_by !== 'system_no_partner' ? assignedPartnerBeforeClear : null);
    emitPartnerOrderCancelled(primaryPartner, existing);
    if (
      cancelled_by !== 'system_no_partner' &&
      assignedPartnerBeforeClear &&
      assignedPartnerBeforeClear !== primaryPartner
    ) {
      emitPartnerOrderCancelled(assignedPartnerBeforeClear, existing);
    }
    emitOrderStatusUpdated(existing, { event: 'cancelled' });
    try {
      await WaitingCustomer.deleteMany({ order_id: { $in: buildOrderIdVariants(orderIdStr) } });
    } catch (_) {}

    res.json({
      success: true,
      message: 'Order cancelled successfully',
      order: existing
    });
  } catch (err) {
    console.error('Error cancelling order:', err);
    res.status(500).json({ error: 'Failed to cancel order' });
  }
});

// Short-lived in-memory cache mapping raw partnerId -> expanded DP_id/mobile variants
// to avoid hitting DeliveryPerson collection on every history filter request.
const _partnerVariantCache = new Map();
const PARTNER_VARIANT_CACHE_TTL_MS = 10 * 60 * 1000;

async function resolvePartnerMatchListCached(partnerId) {
  const key = partnerId.toLowerCase();
  const cached = _partnerVariantCache.get(key);
  if (cached && Date.now() - cached.ts < PARTNER_VARIANT_CACHE_TTL_MS) {
    return cached.list;
  }

  const partnerMatchSet = new Set(buildPartnerIdVariants(partnerId));
  buildPhoneVariants(partnerId).forEach((v) => partnerMatchSet.add(v));
  try {
    const dpDoc = await DeliveryPerson.findOne({
      $or: [
        { DP_id: { $in: buildPartnerIdVariants(partnerId) } },
        { mobile_number: { $in: buildPhoneVariants(partnerId) } }
      ]
    }).select('DP_id mobile_number').lean();
    if (dpDoc) {
      if (dpDoc.DP_id) buildPartnerIdVariants(dpDoc.DP_id).forEach((v) => partnerMatchSet.add(v));
      if (dpDoc.mobile_number) buildPhoneVariants(dpDoc.mobile_number).forEach((v) => partnerMatchSet.add(v));
    }
  } catch (_) {}

  const list = Array.from(partnerMatchSet);
  _partnerVariantCache.set(key, { list, ts: Date.now() });
  return list;
}

// GET /api/order/partner/:partner_id - Get all orders handled by delivery partner (delivery history) with fast indexed date filters
router.get('/partner/:partner_id', async (req, res) => {
  try {
    const partnerId = (req.params.partner_id || '').trim();
    const page = Math.max(1, parseInt(req.query.page) || 1);
    const limit = Math.min(500, Math.max(1, parseInt(req.query.limit) || 100));
    const skip = (page - 1) * limit;
    const startDateRaw = req.query.start_date ? new Date(req.query.start_date.toString()) : null;
    const endDateRaw = req.query.end_date ? new Date(req.query.end_date.toString()) : null;
    const hasValidStart = startDateRaw && !isNaN(startDateRaw.getTime());
    const hasValidEnd = endDateRaw && !isNaN(endDateRaw.getTime());

    // Build indexed query strictly for this partner (cached DP_id + mobile variants)
    const conditions = [];
    if (!partnerId || partnerId === 'all') {
      conditions.push({ status: { $in: ['delivered', 'completed', 'cancelled', 'in_transit', 'picked_up', 'bill_sent', 'purchasing_food', 'accepted', 'queued_accepted'] } });
    } else {
      const partnerMatchList = await resolvePartnerMatchListCached(partnerId);
      conditions.push({ partner_id: { $in: partnerMatchList } });
    }

    if (hasValidStart || hasValidEnd) {
      const range = {};
      if (hasValidStart) range.$gte = startDateRaw;
      if (hasValidEnd) range.$lte = endDateRaw;
      conditions.push({
        $or: [
          { delivered_at: range },
          { cancelled_at: range },
          { created_at: range },
          { updated_at: range }
        ]
      });
    }

    const query = conditions.length === 1 ? conditions[0] : { $and: conditions };

    // Slim list projection (~70% smaller JSON payload); full items & bill images load on order tap
    const projection = 'order_id customer_name customer_phone delivery_address item_name quantity budget partner_id status is_welcome_offer order_type delivery_fee item_total tip_amount grand_total payment_method payment_status cancel_reason cancelled_by cancelled_at delivered_at created_at updated_at';

    const orders = await Order.find(query)
      .select(projection)
      .sort({ created_at: -1 })
      .skip(skip)
      .limit(limit)
      .lean();

    // Avoid redundant countDocuments query when result fits within the requested page limit
    const total = orders.length < limit
      ? skip + orders.length
      : await Order.countDocuments(query);

    res.json({
      success: true,
      page,
      limit,
      total: Math.max(total, orders.length),
      count: orders.length,
      orders
    });
  } catch (err) {
    console.error('Error fetching partner orders:', err);
    res.status(500).json({ error: 'Failed to fetch partner orders', message: err.message });
  }
});

// GET /api/order/:order_id & /api/order/details/:order_id - Get specific order (fast lightweight query with partner enrichment)
const handleGetOrder = async (req, res) => {
  try {
    const rawId = (req.params.order_id || '').toString().trim();
    const order = await Order.findOne({
      order_id: { $in: buildOrderIdVariants(rawId) }
    })
      .select('-messages -assignment_history')
      .lean();
    if (!order) return res.status(404).json({ error: 'Order not found' });
    const enrichedOrder = await enrichOrderWithPartner(order, req);
    let partnerStats = null;
    if (order.status === 'pending' && !order.current_assigned_partner_id) {
      try {
        partnerStats = await getPartnerAvailabilityStats({
          onlyTesterPartners: order.is_test_order === true
        });
      } catch (_) {}
    }
    res.json({ success: true, order: enrichedOrder, partner_stats: partnerStats });
  } catch (err) {
    res.status(500).json({ error: 'Failed to fetch order' });
  }
};
router.get('/details/:order_id', handleGetOrder);
router.get('/:order_id', handleGetOrder);

// POST /api/order/:order_id/message & /api/order/details/:order_id/message - Send chat message for an active order
const handlePostOrderMessage = async (req, res) => {
  try {
    const { sender, sender_name, text, time } = req.body;
    if (!sender || !text) {
      return res.status(400).json({ error: 'sender and text are required' });
    }
    const rawId = (req.params.order_id || '').toString().trim();
    const newMsg = {
      sender,
      sender_name: sender_name || (sender === 'customer' ? 'Customer' : 'Delivery Partner'),
      text,
      time: time || new Date().toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' }),
      timestamp: new Date()
    };
    const order = await Order.findOneAndUpdate(
      { order_id: { $in: buildOrderIdVariants(rawId) } },
      { $push: { messages: newMsg } },
      {
        returnDocument: 'after',
        projection: 'order_id user_id customer_phone partner_id customer_name partner_name messages'
      }
    ).lean();
    if (!order) {
      return res.status(404).json({ error: 'Order not found' });
    }
    emitOrderMessage(order.order_id, newMsg, order);
    res.json({ success: true, message: newMsg, messages: order.messages || [] });
  } catch (err) {
    console.error('Error posting order message:', err);
    res.status(500).json({ error: 'Failed to post message' });
  }
};
router.post('/details/:order_id/message', handlePostOrderMessage);
router.post('/:order_id/message', handlePostOrderMessage);

// GET /api/order/:order_id/messages & /api/order/details/:order_id/messages - Get all messages for this order
const handleGetOrderMessages = async (req, res) => {
  try {
    const rawId = (req.params.order_id || '').toString().trim();
    const order = await Order.findOne({
      order_id: { $in: buildOrderIdVariants(rawId) }
    }).select('messages').lean();
    if (!order) {
      return res.status(404).json({ error: 'Order not found' });
    }
    res.json({ success: true, messages: order.messages || [] });
  } catch (err) {
    console.error('Error fetching order messages:', err);
    res.status(500).json({ error: 'Failed to fetch messages' });
  }
};
router.get('/details/:order_id/messages', handleGetOrderMessages);
router.get('/:order_id/messages', handleGetOrderMessages);

// GET /api/order/admin/all - Comprehensive orders list for Admin Portal
router.get('/admin/all', async (req, res) => {
  try {
    const { status, limit = 200, timeframe } = req.query;
    const filter = {};

    if (timeframe === 'today' || timeframe === 'week' || timeframe === 'month') {
      const now = new Date();
      const istOffsetMs = 5.5 * 60 * 60 * 1000;
      const nowIst = new Date(now.getTime() + istOffsetMs);
      const istYear = nowIst.getUTCFullYear();
      const istMonth = nowIst.getUTCMonth();
      const istDate = nowIst.getUTCDate();
      const istDayOfWeek = nowIst.getUTCDay();
      const istMidnightUtc = (y, m, d) => new Date(Date.UTC(y, m, d, 0, 0, 0, 0) - istOffsetMs);

      if (timeframe === 'today') {
        filter.created_at = { $gte: istMidnightUtc(istYear, istMonth, istDate) };
      } else if (timeframe === 'week') {
        const daysSinceMonday = (istDayOfWeek + 6) % 7;
        filter.created_at = { $gte: istMidnightUtc(istYear, istMonth, istDate - daysSinceMonday) };
      } else if (timeframe === 'month') {
        filter.created_at = { $gte: istMidnightUtc(istYear, istMonth, 1) };
      }
    }

    if (status && status !== 'all') {
      if (status === 'remaining' || status === 'active_pending') {
        filter.status = { $in: ['pending', 'accepted', 'queued_accepted', 'purchasing_food', 'bill_sent', 'picked_up', 'in_transit'] };
      } else if (status === 'accepted') {
        filter.status = { $in: ['accepted', 'queued_accepted', 'purchasing_food', 'bill_sent', 'picked_up', 'in_transit'] };
      } else {
        filter.status = status;
      }
    }

    const orders = await Order.find(filter)
      .sort({ created_at: -1 })
      .limit(Number(limit))
      .lean();

    res.json({
      success: true,
      count: orders.length,
      orders
    });
  } catch (err) {
    console.error('Error fetching admin orders:', err);
    res.status(500).json({ error: 'Failed to fetch orders', details: err.message });
  }
});

// GET /api/order/admin/overview - Real-time statistics for Admin Dashboard (IST-aligned)
router.get('/admin/overview', async (req, res) => {
  try {
    // Compute IST (+05:30) day, week (Monday start), month (1st of month), and 6-month windows
    const now = new Date();
    const istOffsetMs = 5.5 * 60 * 60 * 1000;
    const nowIst = new Date(now.getTime() + istOffsetMs);

    const istYear = nowIst.getUTCFullYear();
    const istMonth = nowIst.getUTCMonth();
    const istDate = nowIst.getUTCDate();
    const istDayOfWeek = nowIst.getUTCDay(); // 0 = Sun, 1 = Mon ... 6 = Sat

    // Helper: IST midnight (00:00:00.000 +05:30) converted to UTC Date
    const istMidnightUtc = (y, m, d) => new Date(Date.UTC(y, m, d, 0, 0, 0, 0) - istOffsetMs);

    const startOfToday = istMidnightUtc(istYear, istMonth, istDate);
    // Current week starts on Monday in IST
    const daysSinceMonday = (istDayOfWeek + 6) % 7;
    const startOfWeek = istMidnightUtc(istYear, istMonth, istDate - daysSinceMonday);
    // Rolling last 7 days (including today) for daily chart
    const startOfLast7Days = istMidnightUtc(istYear, istMonth, istDate - 6);
    // Current calendar month in IST
    const startOfMonth = istMidnightUtc(istYear, istMonth, 1);
    // Last 6 months (including current month)
    const startOf6Months = istMidnightUtc(istYear, istMonth - 5, 1);

    // Active fleet heartbeat cutoff: 30 minutes
    const thirtyMinutesAgo = new Date(Date.now() - 30 * 60 * 1000);

    const activeStatusList = ['pending', 'accepted', 'queued_accepted', 'purchasing_food', 'bill_sent', 'picked_up', 'in_transit'];

    // Single aggregation for period KPIs (Today, This Week, This Month, All-Time)
    const [
      periodStatsAgg,
      daily7Agg,
      monthly6Agg,
      pendingKYCCount,
      liveOnlineLocations
    ] = await Promise.all([
      Order.aggregate([
        {
          $facet: {
            today: [
              { $match: { created_at: { $gte: startOfToday } } },
              {
                $group: {
                  _id: null,
                  total: { $sum: 1 },
                  non_cancelled: { $sum: { $cond: [{ $ne: ['$status', 'cancelled'] }, 1, 0] } },
                  remaining: { $sum: { $cond: [{ $in: ['$status', activeStatusList] }, 1, 0] } },
                  delivered: { $sum: { $cond: [{ $eq: ['$status', 'delivered'] }, 1, 0] } },
                  cancelled: { $sum: { $cond: [{ $eq: ['$status', 'cancelled'] }, 1, 0] } },
                  offer_orders: { $sum: { $cond: [{ $and: [{ $ne: ['$status', 'cancelled'] }, { $eq: ['$is_welcome_offer', true] }] }, 1, 0] } },
                  revenue: { $sum: { $cond: [{ $ne: ['$status', 'cancelled'] }, { $ifNull: ['$grand_total', 0] }, 0] } }
                }
              }
            ],
            week: [
              { $match: { created_at: { $gte: startOfWeek } } },
              {
                $group: {
                  _id: null,
                  total: { $sum: 1 },
                  non_cancelled: { $sum: { $cond: [{ $ne: ['$status', 'cancelled'] }, 1, 0] } },
                  delivered: { $sum: { $cond: [{ $eq: ['$status', 'delivered'] }, 1, 0] } },
                  cancelled: { $sum: { $cond: [{ $eq: ['$status', 'cancelled'] }, 1, 0] } },
                  offer_orders: { $sum: { $cond: [{ $and: [{ $ne: ['$status', 'cancelled'] }, { $eq: ['$is_welcome_offer', true] }] }, 1, 0] } },
                  revenue: { $sum: { $cond: [{ $ne: ['$status', 'cancelled'] }, { $ifNull: ['$grand_total', 0] }, 0] } }
                }
              }
            ],
            month: [
              { $match: { created_at: { $gte: startOfMonth } } },
              {
                $group: {
                  _id: null,
                  total: { $sum: 1 },
                  non_cancelled: { $sum: { $cond: [{ $ne: ['$status', 'cancelled'] }, 1, 0] } },
                  delivered: { $sum: { $cond: [{ $eq: ['$status', 'delivered'] }, 1, 0] } },
                  cancelled: { $sum: { $cond: [{ $eq: ['$status', 'cancelled'] }, 1, 0] } },
                  offer_orders: { $sum: { $cond: [{ $and: [{ $ne: ['$status', 'cancelled'] }, { $eq: ['$is_welcome_offer', true] }] }, 1, 0] } },
                  revenue: { $sum: { $cond: [{ $ne: ['$status', 'cancelled'] }, { $ifNull: ['$grand_total', 0] }, 0] } }
                }
              }
            ],
            all_time: [
              {
                $group: {
                  _id: null,
                  non_cancelled: { $sum: { $cond: [{ $ne: ['$status', 'cancelled'] }, 1, 0] } },
                  pending: { $sum: { $cond: [{ $eq: ['$status', 'pending'] }, 1, 0] } },
                  active: { $sum: { $cond: [{ $in: ['$status', ['accepted', 'queued_accepted', 'purchasing_food', 'bill_sent', 'picked_up', 'in_transit']] }, 1, 0] } },
                  delivered: { $sum: { $cond: [{ $eq: ['$status', 'delivered'] }, 1, 0] } },
                  cancelled: { $sum: { $cond: [{ $eq: ['$status', 'cancelled'] }, 1, 0] } },
                  offer_orders: { $sum: { $cond: [{ $and: [{ $ne: ['$status', 'cancelled'] }, { $eq: ['$is_welcome_offer', true] }] }, 1, 0] } },
                  revenue: { $sum: { $cond: [{ $ne: ['$status', 'cancelled'] }, { $ifNull: ['$grand_total', 0] }, 0] } }
                }
              }
            ]
          }
        }
      ]),
      // Last 7 days daily breakdown (IST)
      Order.aggregate([
        { $match: { created_at: { $gte: startOfLast7Days } } },
        {
          $group: {
            _id: {
              $dateToString: { format: '%Y-%m-%d', date: '$created_at', timezone: 'Asia/Kolkata' }
            },
            orders: { $sum: { $cond: [{ $ne: ['$status', 'cancelled'] }, 1, 0] } },
            delivered: { $sum: { $cond: [{ $eq: ['$status', 'delivered'] }, 1, 0] } },
            cancelled: { $sum: { $cond: [{ $eq: ['$status', 'cancelled'] }, 1, 0] } },
            revenue: { $sum: { $cond: [{ $ne: ['$status', 'cancelled'] }, { $ifNull: ['$grand_total', 0] }, 0] } }
          }
        },
        { $sort: { _id: 1 } }
      ]),
      // Last 6 months monthly breakdown (IST)
      Order.aggregate([
        { $match: { created_at: { $gte: startOf6Months } } },
        {
          $group: {
            _id: {
              $dateToString: { format: '%Y-%m', date: '$created_at', timezone: 'Asia/Kolkata' }
            },
            orders: { $sum: { $cond: [{ $ne: ['$status', 'cancelled'] }, 1, 0] } },
            delivered: { $sum: { $cond: [{ $eq: ['$status', 'delivered'] }, 1, 0] } },
            cancelled: { $sum: { $cond: [{ $eq: ['$status', 'cancelled'] }, 1, 0] } },
            revenue: { $sum: { $cond: [{ $ne: ['$status', 'cancelled'] }, { $ifNull: ['$grand_total', 0] }, 0] } }
          }
        },
        { $sort: { _id: 1 } }
      ]),
      DeliveryPerson.countDocuments({ know_your_partner_status: 'pending' }),
      LiveLocation.find({
        is_online: true,
        last_updated: { $gte: thirtyMinutesAgo }
      }).select('partner_id').lean()
    ]);

    const facet = (periodStatsAgg && periodStatsAgg[0]) || {};
    const tStats = (facet.today && facet.today[0]) || {};
    const wStats = (facet.week && facet.week[0]) || {};
    const mStats = (facet.month && facet.month[0]) || {};
    const aStats = (facet.all_time && facet.all_time[0]) || {};

    // Build complete 7-day array (filling 0s for days with no orders)
    const dailyMap = {};
    for (const row of daily7Agg || []) {
      dailyMap[row._id] = row;
    }
    const dayNames = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
    const weeklyDailyBreakdown = [];
    for (let i = 6; i >= 0; i--) {
      const dIst = new Date(Date.UTC(istYear, istMonth, istDate - i));
      const key = dIst.toISOString().slice(0, 10);
      const row = dailyMap[key] || {};
      weeklyDailyBreakdown.push({
        date: key,
        label: i === 0 ? 'Today' : dayNames[dIst.getUTCDay()],
        orders: row.orders || 0,
        delivered: row.delivered || 0,
        cancelled: row.cancelled || 0,
        revenue: Math.round((row.revenue || 0) * 100) / 100
      });
    }

    // Build complete 6-month array (filling 0s for months with no orders)
    const monthMap = {};
    for (const row of monthly6Agg || []) {
      monthMap[row._id] = row;
    }
    const monthNames = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    const monthlyTrendBreakdown = [];
    for (let i = 5; i >= 0; i--) {
      const mIst = new Date(Date.UTC(istYear, istMonth - i, 1));
      const key = `${mIst.getUTCFullYear()}-${String(mIst.getUTCMonth() + 1).padStart(2, '0')}`;
      const row = monthMap[key] || {};
      monthlyTrendBreakdown.push({
        month: key,
        label: monthNames[mIst.getUTCMonth()],
        orders: row.orders || 0,
        delivered: row.delivered || 0,
        cancelled: row.cancelled || 0,
        revenue: Math.round((row.revenue || 0) * 100) / 100
      });
    }

    // Accurate active fleet: ONLY count partners who sent a live heartbeat AND have approved KYC
    const activePartnerIds = (liveOnlineLocations || []).map(l => l.partner_id).filter(Boolean);
    let onlinePartners = 0;
    if (activePartnerIds.length > 0) {
      onlinePartners = await DeliveryPerson.countDocuments({
        know_your_partner_status: { $in: ['approved', 'completed'] },
        dp_status: 'online',
        $or: [
          { DP_id: { $in: activePartnerIds } },
          { mobile_number: { $in: activePartnerIds } }
        ]
      });
    }

    const round2 = (n) => Math.round((Number(n) || 0) * 100) / 100;
    const avgVal = (rev, cnt) => (cnt > 0 ? Math.round(rev / cnt) : 0);

    const todayOrders = tStats.total || 0;
    const todayNonCancelled = tStats.non_cancelled || 0;
    const todayRevenue = round2(tStats.revenue);

    const weeklyOrders = wStats.non_cancelled || 0;
    const weeklyRevenue = round2(wStats.revenue);

    const monthlyOrders = mStats.non_cancelled || 0;
    const monthlyRevenue = round2(mStats.revenue);

    const totalOrdersAllTime = aStats.non_cancelled || 0;
    const totalRevenueAllTime = round2(aStats.revenue);

    res.json({
      success: true,
      today_orders: todayOrders,
      today_remaining_orders: tStats.remaining || 0,
      today_delivered_orders: tStats.delivered || 0,
      today_cancelled_orders: tStats.cancelled || 0,
      today_offer_orders: tStats.offer_orders || 0,
      today_revenue: todayRevenue,
      today_avg_order_value: avgVal(todayRevenue, todayNonCancelled),

      weekly_orders: weeklyOrders,
      weekly_total_orders: wStats.total || 0,
      weekly_delivered_orders: wStats.delivered || 0,
      weekly_cancelled_orders: wStats.cancelled || 0,
      weekly_offer_orders: wStats.offer_orders || 0,
      weekly_revenue: weeklyRevenue,
      weekly_avg_order_value: avgVal(weeklyRevenue, weeklyOrders),

      monthly_orders: monthlyOrders,
      monthly_total_orders: mStats.total || 0,
      monthly_delivered_orders: mStats.delivered || 0,
      monthly_cancelled_orders: mStats.cancelled || 0,
      monthly_offer_orders: mStats.offer_orders || 0,
      monthly_revenue: monthlyRevenue,
      monthly_avg_order_value: avgVal(monthlyRevenue, monthlyOrders),

      total_orders_all_time: totalOrdersAllTime,
      pending_orders: aStats.pending || 0,
      active_orders: aStats.active || 0,
      completed_orders: aStats.delivered || 0,
      cancelled_orders: aStats.cancelled || 0,
      all_time_offer_orders: aStats.offer_orders || 0,
      total_revenue_all_time: totalRevenueAllTime,
      all_time_avg_order_value: avgVal(totalRevenueAllTime, totalOrdersAllTime),

      weekly_daily_breakdown: weeklyDailyBreakdown,
      monthly_trend_breakdown: monthlyTrendBreakdown,

      online_partners: onlinePartners,
      pending_kyc: pendingKYCCount
    });
  } catch (err) {
    console.error('Error fetching admin overview:', err);
    res.status(500).json({ error: err.message });
  }
});

// GET /api/order/admin/active-fleet - Real-time list of verified online delivery partners
router.get('/admin/active-fleet', async (req, res) => {
  try {
    const thirtyMinutesAgo = new Date(Date.now() - 30 * 60 * 1000);
    const liveOnlineLocations = await LiveLocation.find({
      is_online: true,
      last_updated: { $gte: thirtyMinutesAgo }
    }).select('partner_id status last_updated latitude longitude').lean();

    const activePartnerIds = (liveOnlineLocations || []).map(l => l.partner_id).filter(Boolean);
    if (activePartnerIds.length === 0) {
      return res.json({ success: true, count: 0, fleet: [] });
    }

    const verifiedPartners = await DeliveryPerson.find({
      know_your_partner_status: { $in: ['approved', 'completed'] },
      dp_status: 'online',
      $or: [
        { DP_id: { $in: activePartnerIds } },
        { mobile_number: { $in: activePartnerIds } }
      ]
    }).select('DP_id name mobile_number email dp_status know_your_partner_status').lean();

    const fleet = verifiedPartners.map(p => {
      const loc = liveOnlineLocations.find(l => l.partner_id === p.DP_id || l.partner_id === p.mobile_number);
      return {
        dp_id: p.DP_id,
        name: p.name,
        mobile_number: p.mobile_number,
        live_status: loc?.status || 'idle',
        last_updated: loc?.last_updated || null,
        latitude: loc?.latitude || null,
        longitude: loc?.longitude || null
      };
    });

    res.json({ success: true, count: fleet.length, fleet });
  } catch (err) {
    console.error('Error fetching active fleet:', err);
    res.status(500).json({ error: err.message });
  }
});

// DELETE /api/order/admin/:order_id - Cancel order from Admin (keeps data in DB, marks cancelled by admin, exits both partner & customer)
router.delete('/admin/:order_id', async (req, res) => {
  try {
    const rawOrderId = (req.params.order_id || '').toString().trim();
    if (!rawOrderId) {
      return res.status(400).json({ error: 'order_id is required' });
    }

    const orderVariants = buildOrderIdVariants(rawOrderId);
    const existing = await Order.findOne({ order_id: { $in: orderVariants } });
    if (!existing) {
      return res.status(404).json({ error: 'Order not found' });
    }

    const assignedPartnerBeforeClear = existing.current_assigned_partner_id;
    const primaryPartner = existing.partner_id || assignedPartnerBeforeClear;

    if (existing.status !== 'cancelled') {
      existing.status = 'cancelled';
      existing.cancelled_by = 'admin';
      existing.cancel_reason = 'Cancelled by admin';
      existing.cancelled_at = new Date();
      existing.current_assigned_partner_id = null;
      existing.assignment_expires_at = null;
      await existing.save();
    }

    // Free delivery partner or activate their next queued order
    if (primaryPartner) {
      try {
        const activatedNext = await activateNextQueuedOrder(primaryPartner, existing.order_id);
        if (activatedNext) {
          emitOrderStatusUpdated(activatedNext, { event: 'queued_activated' });
        } else {
          const stillHasPrimary = await Order.exists({
            partner_id: { $in: buildPartnerIdVariants(primaryPartner) },
            order_id: { $ne: existing.order_id },
            status: { $in: ['accepted', 'purchasing_food', 'bill_sent', 'picked_up', 'in_transit'] }
          });
          if (!stillHasPrimary) {
            await LiveLocation.updateMany(
              { partner_id: { $in: buildPartnerIdVariants(primaryPartner) }, is_online: true },
              { $set: { status: 'idle', order_id: null, last_updated: new Date() } }
            );
            notifyWaitingCustomersThatPartnerIsAvailable({ partner_id: primaryPartner }).catch(() => {});
          }
        }
      } catch (partnerErr) {
        console.warn('Warning freeing partner on admin order cancel:', partnerErr.message);
      }
    }

    // Remove any waiting-customer entry for this order
    try {
      await WaitingCustomer.deleteMany({ order_id: { $in: orderVariants } });
    } catch (_) {}

    // Save notifications in DB for both customer and partner
    try {
      const Notification = require('../models/Notification');
      if (existing.user_id) {
        const custNotifId = await getNextSequence('notification_id', 'NOTIF-', 4);
        await Notification.create({
          notification_id: custNotifId,
          recipient_id: existing.user_id,
          recipient_type: 'customer',
          order_id: existing.order_id,
          title: 'Order Cancelled by Admin',
          message: `Order #${existing.order_id} was cancelled by admin.`
        });
      }
      if (primaryPartner) {
        const dpNotifId = await getNextSequence('notification_id', 'NOTIF-', 4);
        await Notification.create({
          notification_id: dpNotifId,
          recipient_id: primaryPartner,
          recipient_type: 'partner',
          order_id: existing.order_id,
          title: 'Order Cancelled by Admin',
          message: `Order #${existing.order_id} was cancelled by admin.`
        });
      }
    } catch (notifErr) {
      console.warn('Warning saving admin cancel notification:', notifErr.message);
    }

    // Emit real-time cancellation to BOTH delivery partner and customer so both exit the order immediately
    if (primaryPartner) {
      emitPartnerOrderCancelled(primaryPartner, existing);
    }
    if (assignedPartnerBeforeClear && assignedPartnerBeforeClear !== primaryPartner) {
      emitPartnerOrderCancelled(assignedPartnerBeforeClear, existing);
    }
    emitOrderStatusUpdated(existing, { event: 'cancelled' });

    console.log(`🛑 Admin cancelled order ${existing.order_id} (kept in DB as cancelled by admin)`);
    res.json({
      success: true,
      message: 'Order cancelled by admin',
      order_id: existing.order_id,
      order: existing
    });
  } catch (err) {
    console.error('Error cancelling order from admin:', err);
    res.status(500).json({ error: 'Failed to cancel order: ' + err.message });
  }
});

// GET /api/order/debug/list-all - Inspect all recent orders for diagnostics
router.get('/debug/list-all', async (req, res) => {
  try {
    const orders = await Order.find({}).select('order_id user_id customer_name customer_phone status partner_id partner_name customer_latitude customer_longitude created_at updated_at').sort({ created_at: -1 }).limit(20);
    const LiveLocation = require('../models/LiveLocation');
    const locations = await LiveLocation.find({}).select('partner_id is_online status latitude longitude');
    const dps = await DeliveryPerson.find({}).select('DP_id name mobile_number dp_status');
    res.json({
      success: true,
      orders,
      locations,
      delivery_persons: dps
    });
  } catch (err) {
    res.status(500).json({ error: err.message });
  }
});

// POST /api/order/debug/reset-all - Cancel all stuck/abandoned test orders
router.post('/debug/reset-all', async (req, res) => {
  try {
    const result = await Order.updateMany(
      { status: { $in: ['pending', 'accepted', 'purchasing_food', 'bill_sent', 'picked_up', 'in_transit'] } },
      { status: 'cancelled', cancel_reason: 'Admin test cleanup', cancelled_at: new Date() }
    );
    const LiveLocation = require('../models/LiveLocation');
    await LiveLocation.updateMany({}, { is_online: true, status: 'idle' });
    await DeliveryPerson.updateMany({}, { dp_status: 'online' });
    res.json({ success: true, message: 'All stuck test orders cancelled', modifiedCount: result.modifiedCount });
  } catch (err) {
    res.status(500).json({ error: err.message });
  }
});

// POST /api/order/waiting-customer - Register customer when no delivery partner is available
router.post('/waiting-customer', async (req, res) => {
  try {
    const {
      user_id,
      customer_name,
      customer_phone,
      reason,
      order_id,
      item_name,
      quantity,
      budget,
      delivery_address,
      order_type,
      is_welcome_offer
    } = req.body;
    if (!user_id && !customer_phone) {
      return res.status(400).json({ error: 'user_id or customer_phone is required' });
    }

    let finalItem = (item_name || '').toString().trim();
    let finalQty = Number(quantity) || 1;
    let finalBudget = Number(budget) || 0;
    let finalAddr = (delivery_address || '').toString().trim();
    let finalType = (order_type || 'regular').toString();
    let finalWelcome = is_welcome_offer === true;

    if (order_id && (!finalItem || !finalBudget || !finalAddr)) {
      try {
        const ord = await Order.findOne({ order_id: order_id.toString().trim() })
          .select('item_name quantity budget delivery_address order_type is_welcome_offer')
          .lean();
        if (ord) {
          if (!finalItem && ord.item_name) finalItem = ord.item_name.toString().trim();
          if (ord.quantity) finalQty = Number(ord.quantity) || finalQty;
          if (!finalBudget && ord.budget) finalBudget = Number(ord.budget) || finalBudget;
          if (!finalAddr && ord.delivery_address) finalAddr = ord.delivery_address.toString().trim();
          if (ord.order_type) finalType = ord.order_type.toString();
          if (ord.is_welcome_offer === true) finalWelcome = true;
        }
      } catch (_) {}
    }

    const updatePayload = {
      user_id: user_id || '',
      customer_name: customer_name || 'Customer',
      customer_phone: customer_phone || '',
      reason: reason || 'no_partner_available',
      order_id: order_id || '',
      item_name: finalItem,
      quantity: finalQty,
      budget: finalBudget,
      delivery_address: finalAddr,
      order_type: finalType,
      is_welcome_offer: finalWelcome,
      requested_at: new Date(),
      notified: false
    };

    // Max 1 partner_available notification per customer per IST day
    const Notification = require('../models/Notification');
    const recipientVariants = buildCustomerRecipientVariants(user_id, customer_phone);
    if (recipientVariants.length > 0) {
      const alreadyNotifiedToday = await Notification.exists({
        type: 'partner_available',
        recipient_type: 'customer',
        recipient_id: { $in: recipientVariants },
        created_at: { $gte: getStartOfTodayIstUtc() }
      });
      if (alreadyNotifiedToday) {
        return res.json({ success: true, already_notified_today: true });
      }
    }

    // If this order was already registered & notified once, never re-arm it for duplicate alerts
    if (order_id) {
      const existingForOrder = await WaitingCustomer.findOne({ order_id }).lean();
      if (existingForOrder) {
        return res.json({ success: true, waiting_customer: existingForOrder, already_registered: true });
      }
    }

    const record = await WaitingCustomer.findOneAndUpdate(
      {
        $or: [
          ...(user_id ? [{ user_id }] : []),
          ...(customer_phone ? [{ customer_phone }] : [])
        ],
        notified: false
      },
      updatePayload,
      { upsert: true, new: true, setDefaultsOnInsert: true }
    );
    console.log(`📝 Saved unserved customer waiting notification entry for user: ${user_id || customer_phone} (reason: ${reason})`);
    res.json({ success: true, waiting_customer: record });
  } catch (err) {
    console.error('Error saving waiting customer:', err);
    res.status(500).json({ error: 'Failed to save waiting customer' });
  }
});

function buildCustomerRecipientVariants(rawId, extraPhone = '') {
  const variants = new Set();
  for (const val of [rawId, extraPhone]) {
    const s = (val || '').toString().trim();
    if (!s) continue;
    variants.add(s);
    const digits = s.replace(/\D/g, '');
    if (digits.length >= 10) {
      const ten = digits.slice(-10);
      variants.add(digits);
      variants.add(ten);
      variants.add(`+91${ten}`);
      variants.add(`+91 ${ten}`);
    }
  }
  return Array.from(variants);
}

// GET /api/order/notifications/:user_id - Get customer notifications (supports ?all=true for full inbox & ?phone=)
router.get('/notifications/:user_id', async (req, res) => {
  try {
    const Notification = require('../models/Notification');
    const { user_id } = req.params;
    const includeAll = req.query.all === 'true';
    const idVariants = buildCustomerRecipientVariants(user_id, req.query.phone || '');

    const query = {
      recipient_id: { $in: idVariants },
      recipient_type: 'customer',
    };
    if (!includeAll) {
      query.is_read = false;
    }

    const notifs = await Notification.find(query)
      .sort({ created_at: -1 })
      .limit(includeAll ? 50 : 10)
      .lean();

    const unreadCount = (!includeAll && (notifs || []).length < 10)
      ? (notifs || []).length
      : await Notification.countDocuments({
          recipient_id: { $in: idVariants },
          recipient_type: 'customer',
          is_read: false,
        });

    res.json({
      success: true,
      unread_count: unreadCount,
      notifications: notifs || [],
    });
  } catch (err) {
    console.error('Error fetching customer notifications:', err);
    res.status(500).json({ error: 'Failed to get notifications' });
  }
});

// DELETE /api/order/notifications/clear/:user_id - Clear all notifications for a user
router.delete('/notifications/clear/:user_id', async (req, res) => {
  try {
    const Notification = require('../models/Notification');
    const { user_id } = req.params;
    const idVariants = buildCustomerRecipientVariants(user_id, req.query.phone || '');
    await Notification.deleteMany({
      recipient_id: { $in: idVariants },
      recipient_type: 'customer',
    });
    res.json({ success: true, message: 'All notifications cleared' });
  } catch (err) {
    console.error('Error clearing customer notifications:', err);
    res.status(500).json({ error: 'Failed to clear notifications' });
  }
});

// DELETE /api/order/notifications/item/:notification_id - Delete single notification
router.delete('/notifications/item/:notification_id', async (req, res) => {
  try {
    const Notification = require('../models/Notification');
    const { notification_id } = req.params;
    await Notification.deleteOne({ notification_id });
    res.json({ success: true, message: 'Notification deleted' });
  } catch (err) {
    console.error('Error deleting notification:', err);
    res.status(500).json({ error: 'Failed to delete notification' });
  }
});

// POST /api/order/notifications/mark-read - Mark customer notifications as read
router.post('/notifications/mark-read', async (req, res) => {
  try {
    const Notification = require('../models/Notification');
    const { notification_ids, user_id, phone } = req.body;
    if (notification_ids && Array.isArray(notification_ids) && notification_ids.length > 0) {
      await Notification.updateMany(
        { notification_id: { $in: notification_ids } },
        { is_read: true }
      );
    } else if (user_id || phone) {
      const idVariants = buildCustomerRecipientVariants(user_id || '', phone || '');
      await Notification.updateMany(
        { recipient_id: { $in: idVariants }, recipient_type: 'customer' },
        { is_read: true }
      );
    }
    res.json({ success: true });
  } catch (err) {
    console.error('Error marking notifications as read:', err);
    res.status(500).json({ error: 'Failed to mark notifications read' });
  }
});

module.exports = router;

