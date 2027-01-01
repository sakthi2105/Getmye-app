const { Server } = require('socket.io');
const { buildPartnerIdVariants, buildPhoneVariants } = require('../utils/idVariants');
const {
  sendPartnerNewOrderPush,
  sendPartnerOrderCancelledPush,
  sendCustomerOrderStatusPush,
  sendOrderMessagePush,
  sendCustomerPartnerAvailablePush,
  sendCustomerAdminNotificationPush
} = require('./fcmService');

let io = null;

/**
 * Normalizes a partner ID into a canonical digit/lowercase key
 * so formats like "dp_0", "DP000", "dp_1", "DP001" share the same room.
 */
function normalizePartnerKey(id) {
  if (id === undefined || id === null) return '';
  const s = id.toString().trim().toLowerCase();
  if (!s) return '';
  const digits = s.replace(/[^0-9]/g, '');
  if (digits.length > 0) {
    const stripped = digits.replace(/^0+/, '');
    return stripped.length > 0 ? stripped : '0';
  }
  return s;
}

function getPartnerRoomNames(partnerId) {
  if (!partnerId) return [];
  const raw = partnerId.toString().trim().toLowerCase();
  if (!raw) return [];
  const key = normalizePartnerKey(raw);
  const rooms = new Set([`partner_raw_${raw}`]);
  if (key) {
    rooms.add(`partner_key_${key}`);
  }
  return Array.from(rooms);
}

function getOrderRoomName(orderId) {
  if (!orderId) return '';
  return `order_${orderId.toString().trim().toUpperCase()}`;
}

function getCustomerRoomNames(userId, phone) {
  const rooms = new Set();
  if (userId && userId.toString().trim()) {
    const rawId = userId.toString().trim().toLowerCase();
    rooms.add(`customer_${rawId}`);
    buildPhoneVariants(rawId).forEach((v) => {
      const clean = v.toString().trim().toLowerCase();
      if (clean) {
        rooms.add(`customer_${clean}`);
        rooms.add(`customer_phone_${clean}`);
      }
    });
  }
  if (phone && phone.toString().trim()) {
    const p = phone.toString().trim().toLowerCase();
    rooms.add(`customer_${p}`);
    rooms.add(`customer_phone_${p}`);
    buildPhoneVariants(p).forEach((v) => {
      const clean = v.toString().trim().toLowerCase();
      if (clean) {
        rooms.add(`customer_${clean}`);
        rooms.add(`customer_phone_${clean}`);
      }
    });
  }
  return Array.from(rooms);
}

/**
 * Strips bulky fields (messages array, assignment_history, and legacy base64 blobs)
 * from order payloads sent over Socket.IO so real-time updates arrive instantly.
 */
function sanitizeOrderForSocket(order) {
  if (!order || typeof order !== 'object') return order;
  const slim = { ...order };
  delete slim.messages;
  delete slim.assignment_history;
  if (typeof slim.partner_profile_picture === 'string' && slim.partner_profile_picture.length > 2000 && !slim.partner_profile_picture.startsWith('http')) {
    delete slim.partner_profile_picture;
  }
  if (typeof slim.bill_image_url === 'string' && slim.bill_image_url.length > 2000 && !slim.bill_image_url.startsWith('http')) {
    delete slim.bill_image_url;
  }
  if (Array.isArray(slim.bill_images)) {
    slim.bill_images = slim.bill_images.filter((u) => typeof u === 'string' && (u.startsWith('http') || u.length <= 2000));
  }
  return slim;
}

// Throttle async MongoDB writes for high-frequency WebSocket GPS tracking updates
const _lastTrackingDbWriteMs = new Map();
const TRACKING_DB_WRITE_INTERVAL_MS = 4000;

function initSocket(httpServer) {
  io = new Server(httpServer, {
    cors: {
      origin: '*',
      methods: ['GET', 'POST', 'PUT', 'DELETE', 'OPTIONS']
    },
    transports: ['websocket', 'polling'],
    perMessageDeflate: false,
    pingInterval: 15000,
    pingTimeout: 20000
  });

  io.on('connection', (socket) => {
    const transport = socket.conn?.transport?.name || 'unknown';
    console.log(`🔌 [Socket.IO] Client connected: ${socket.id} (${transport})`);

    socket.on('join_partner', (payload) => {
      const pId = typeof payload === 'string' ? payload : payload?.partnerId || payload?.partner_id;
      const rooms = getPartnerRoomNames(pId);
      rooms.forEach((r) => socket.join(r));
      const key = normalizePartnerKey(pId);
      if (key) socket.join(`partner_track_${key}`);
      if (rooms.length > 0) {
        console.log(`🔌 [Socket.IO] Partner joined: ${pId} -> ${rooms.join(', ')}`);
      }
    });

    socket.on('leave_partner', (payload) => {
      const pId = typeof payload === 'string' ? payload : payload?.partnerId || payload?.partner_id;
      getPartnerRoomNames(pId).forEach((r) => socket.leave(r));
      const key = normalizePartnerKey(pId);
      if (key) socket.leave(`partner_track_${key}`);
    });

    socket.on('join_customer', (payload) => {
      const userId = typeof payload === 'string' ? payload : payload?.userId || payload?.user_id;
      const phone = typeof payload === 'object' ? (payload?.phone || payload?.mobile_number) : null;
      const rooms = getCustomerRoomNames(userId, phone);
      rooms.forEach((r) => socket.join(r));
      if (rooms.length > 0) {
        console.log(`🔌 [Socket.IO] Customer joined: ${rooms.join(', ')}`);
      }
    });

    socket.on('join_order', (payload) => {
      const oId = typeof payload === 'string' ? payload : payload?.orderId || payload?.order_id;
      const room = getOrderRoomName(oId);
      if (room) socket.join(room);
    });

    socket.on('leave_order', (payload) => {
      const oId = typeof payload === 'string' ? payload : payload?.orderId || payload?.order_id;
      const room = getOrderRoomName(oId);
      if (room) socket.leave(room);
    });

    socket.on('join_tracking_partner', async (payload) => {
      const pId = typeof payload === 'string' ? payload : payload?.partnerId || payload?.partner_id;
      const key = normalizePartnerKey(pId);
      if (key) {
        socket.join(`partner_track_${key}`);
        // Push the partner's latest known coordinates immediately so the map snaps right away
        try {
          const LiveLocation = require('../models/LiveLocation');
          const loc = await LiveLocation.findOne({
            partner_id: { $in: buildPartnerIdVariants(pId) }
          }).sort({ last_updated: -1 }).lean();
          if (loc && loc.latitude != null && loc.longitude != null) {
            socket.emit('tracking:location_updated', { partner_id: loc.partner_id, location: loc });
          }
        } catch (_) {}
      }
    });

    // Direct WebSocket live GPS stream: broadcast to customer instantly, persist to MongoDB asynchronously
    socket.on('tracking:update', (payload) => {
      try {
        if (!payload || typeof payload !== 'object') return;
        const pId = (payload.partner_id || payload.partnerId || '').toString().trim();
        const lat = Number(payload.latitude);
        const lng = Number(payload.longitude);
        if (!pId || Number.isNaN(lat) || Number.isNaN(lng)) return;

        const orderId = (payload.order_id || payload.orderId || '').toString().trim() || null;
        const isOnlineVal = payload.is_online !== undefined ? Boolean(payload.is_online) : true;
        const loc = {
          partner_id: pId,
          order_id: orderId,
          latitude: lat,
          longitude: lng,
          heading: Number(payload.heading) || 0,
          speed: Number(payload.speed) || 0,
          status: payload.status || (isOnlineVal ? 'in_transit' : 'offline'),
          is_online: isOnlineVal,
          last_updated: new Date()
        };

        // 1. Broadcast immediately over WebSocket (zero DB wait!)
        emitTrackingUpdate(loc);

        // 2. Persist to MongoDB in the background (throttled per partner to reduce load)
        const key = normalizePartnerKey(pId) || pId.toLowerCase();
        const nowMs = Date.now();
        const prevMs = _lastTrackingDbWriteMs.get(key) || 0;
        if (nowMs - prevMs >= TRACKING_DB_WRITE_INTERVAL_MS || payload.force_db === true) {
          _lastTrackingDbWriteMs.set(key, nowMs);
          setImmediate(async () => {
            try {
              const LiveLocation = require('../models/LiveLocation');
              const variants = buildPartnerIdVariants(pId);
              const existing = await LiveLocation.findOne({ partner_id: { $in: variants } }).select('partner_id').lean();
              await LiveLocation.findOneAndUpdate(
                { partner_id: existing ? existing.partner_id : pId },
                { $set: loc },
                { upsert: true }
              );
            } catch (_) {}
          });
        }
      } catch (_) {}
    });

    socket.on('join_admin', () => {
      socket.join('admin_dashboard');
    });

    // Lightweight socket heartbeat so online partners remain marked live without HTTP polling
    socket.on('partner:heartbeat', async (payload) => {
      try {
        const pId = typeof payload === 'string' ? payload : payload?.partnerId || payload?.partner_id;
        if (!pId || !pId.toString().trim()) return;
        const LiveLocation = require('../models/LiveLocation');
        const DeliveryPerson = require('../models/DeliveryPerson');
        const Order = require('../models/Order');
        const raw = pId.toString().trim();
        const partnerIdVariants = buildPartnerIdVariants(raw);
        const partnerPhoneVariants = buildPhoneVariants(raw);
        const partnerDoc = await DeliveryPerson.findOne({
          $or: [
            { DP_id: { $in: partnerIdVariants } },
            { mobile_number: { $in: partnerPhoneVariants } }
          ]
        }).select('DP_id dp_status').lean();
        if (!partnerDoc || !/^online$/i.test(partnerDoc.dp_status || '')) return;

        const canonicalId = partnerDoc.DP_id;
        const allPartnerVariants = Array.from(new Set([
          ...partnerIdVariants,
          ...buildPartnerIdVariants(canonicalId)
        ]));
        const existingLoc = await LiveLocation.findOne({
          partner_id: { $in: allPartnerVariants }
        }).select('partner_id is_online last_updated').lean();

        const prevUpdatedAt = existingLoc && existingLoc.last_updated ? new Date(existingLoc.last_updated).getTime() : 0;
        const wasHeartbeatExpired = !existingLoc || existingLoc.is_online !== true || (Date.now() - prevUpdatedAt) > 45 * 1000;

        const setFields = { is_online: true, last_updated: new Date() };
        if (typeof payload === 'object' && payload?.latitude != null && payload?.longitude != null) {
          setFields.latitude = Number(payload.latitude);
          setFields.longitude = Number(payload.longitude);
        }

        await LiveLocation.findOneAndUpdate(
          { partner_id: existingLoc ? existingLoc.partner_id : canonicalId },
          { $set: setFields },
          { upsert: true }
        );

        if (wasHeartbeatExpired) {
          const activeCount = await Order.countDocuments({
            partner_id: { $in: allPartnerVariants },
            status: { $in: ['bill_sent', 'picked_up', 'in_transit', 'queued_accepted'] }
          });
          if (activeCount === 0) {
            const { notifyWaitingCustomersThatPartnerIsAvailable } = require('./orderDispatchService');
            notifyWaitingCustomersThatPartnerIsAvailable({ partner_id: canonicalId }).catch(() => {});
          }
        }
      } catch (_) {}
    });
  });

  console.log('🔌 [Socket.IO] Real-time server initialized');
  return io;
}

function getIO() {
  return io;
}

function toPlain(doc) {
  if (!doc) return null;
  return typeof doc.toObject === 'function' ? doc.toObject() : doc;
}

function emitPartnerNewOrder(partnerId, orderDoc) {
  if (!partnerId || !orderDoc) return;
  const order = toPlain(orderDoc);
  // Strict cooldown/capacity guard: never send Socket event or FCM alarm push
  // while partner is inside the 60s queue accept cooldown, late-stage, or at max 3 active orders.
  Promise.resolve()
    .then(async () => {
      try {
        const { getPartnerAcceptBlockState } = require('./orderDispatchService');
        const block = await getPartnerAcceptBlockState(partnerId, {
          excludeOrderId: order.order_id
        });
        if (block && block.blocked) {
          console.log(`🛡️ [Cooldown Guard] Blocked partner:new_order & FCM alarm for ${partnerId} on #${order.order_id} (reason=${block.reason}, remaining=${block.cooldownRemainingSeconds}s)`);
          return;
        }
      } catch (guardErr) {
        console.warn('⚠️ [Cooldown Guard] Check error (blocking emit safely):', guardErr.message);
        return;
      }

      // Non-blocking FCM push so partner gets alerted even if app is minimized or closed
      sendPartnerNewOrderPush(partnerId, order).catch(() => {});
      if (io) {
        const rooms = getPartnerRoomNames(partnerId);
        if (rooms.length > 0) {
          let target = io;
          rooms.forEach((r) => {
            target = target.to(r);
          });
          target.emit('partner:new_order', { order, partner_id: partnerId });
        }
      }
      emitOrderStatusUpdated(order, { event: 'assigned' });
    })
    .catch(() => {});
}

function emitPartnerOrderUnassigned(partnerId, payload = {}) {
  if (!io || !partnerId) return;
  const rooms = getPartnerRoomNames(partnerId);
  if (rooms.length > 0) {
    let target = io;
    rooms.forEach((r) => {
      target = target.to(r);
    });
    target.emit('partner:order_unassigned', payload);
  }
}

function emitPartnerOrderCancelled(partnerId, orderDoc) {
  if (!orderDoc) return;
  const order = toPlain(orderDoc);
  if (partnerId) {
    // Non-blocking FCM push to partner
    sendPartnerOrderCancelledPush(partnerId, order).catch(() => {});
    if (io) {
      const rooms = getPartnerRoomNames(partnerId);
      if (rooms.length > 0) {
        let target = io;
        rooms.forEach((r) => {
          target = target.to(r);
        });
        target.emit('partner:order_cancelled', {
          order_id: order.order_id,
          cancel_reason: order.cancel_reason || 'Order was cancelled',
          cancelled_by: order.cancelled_by || 'customer',
          order
        });
      }
    }
  }
  emitOrderStatusUpdated(order, { event: 'cancelled', skipFcm: true });
}

function emitOrderStatusUpdated(orderDoc, extra = {}) {
  if (!orderDoc) return;
  const order = toPlain(orderDoc);
  // Non-blocking FCM push to customer for order milestones
  if (!extra.skipFcm) {
    sendCustomerOrderStatusPush(order, extra).catch(() => {});
  }
  if (!io) return;
  const slimOrder = sanitizeOrderForSocket(order);
  const payload = { order_id: order.order_id, status: order.status, order: slimOrder, ...extra };

  const targets = new Set();
  const orderRoom = getOrderRoomName(order.order_id);
  if (orderRoom) targets.add(orderRoom);

  getCustomerRoomNames(order.user_id, order.customer_phone).forEach((r) => targets.add(r));
  getPartnerRoomNames(order.partner_id).forEach((r) => targets.add(r));
  getPartnerRoomNames(order.current_assigned_partner_id).forEach((r) => targets.add(r));
  targets.add('admin_dashboard');

  let emitter = io;
  targets.forEach((r) => {
    emitter = emitter.to(r);
  });
  emitter.emit('order:status_updated', payload);
}

function emitOrderMessage(orderId, message, orderDoc = null) {
  if (!orderId || !message) return;
  // Non-blocking FCM push for chat messages when recipient app is in background/closed
  sendOrderMessagePush(orderId, message, toPlain(orderDoc)).catch(() => {});
  if (!io) return;
  const targets = new Set();
  const orderRoom = getOrderRoomName(orderId);
  if (orderRoom) targets.add(orderRoom);
  if (orderDoc) {
    const order = toPlain(orderDoc);
    getCustomerRoomNames(order.user_id, order.customer_phone).forEach((r) => targets.add(r));
    getPartnerRoomNames(order.partner_id).forEach((r) => targets.add(r));
  }
  let emitter = io;
  targets.forEach((r) => {
    emitter = emitter.to(r);
  });
  emitter.emit('order:message', { order_id: orderId, message });
}

function emitTrackingUpdate(locationDoc) {
  if (!io || !locationDoc) return;
  const loc = toPlain(locationDoc);
  const targets = new Set();
  if (loc.order_id) {
    const orderRoom = getOrderRoomName(loc.order_id);
    if (orderRoom) targets.add(orderRoom);
  }
  const key = normalizePartnerKey(loc.partner_id);
  if (key) targets.add(`partner_track_${key}`);
  if (targets.size === 0) return;

  let emitter = io;
  targets.forEach((r) => {
    emitter = emitter.to(r);
  });
  emitter.emit('tracking:location_updated', { partner_id: loc.partner_id, location: loc });
}

function emitCustomerPartnerAvailable(recipientId, payload = {}) {
  if (!recipientId) return;
  sendCustomerPartnerAvailablePush(recipientId, payload).catch(() => {});
  if (!io) return;
  const rooms = getCustomerRoomNames(recipientId, recipientId);
  if (rooms.length === 0) return;
  let emitter = io;
  rooms.forEach((r) => {
    emitter = emitter.to(r);
  });
  emitter.emit('customer:partner_available', payload);
}

function emitOfferStockUpdated(bannerDoc) {
  if (!io || !bannerDoc) return;
  const banner = toPlain(bannerDoc);
  io.emit('offer_stock:updated', {
    banner_id: banner.banner_id || null,
    stock_remaining: Math.max(0, Number(banner.stock_remaining) || 0),
    total_stock: Math.max(0, Number(banner.total_stock) || 0),
    stock_date: banner.stock_date || null
  });
}

function emitCustomerAdminNotification(userId, phone, payload = {}) {
  if (!userId && !phone) return;
  sendCustomerAdminNotificationPush(userId, phone, payload).catch(() => {});
  if (!io) return;
  const rooms = getCustomerRoomNames(userId, phone);
  if (rooms.length === 0) return;
  let emitter = io;
  rooms.forEach((r) => {
    emitter = emitter.to(r);
  });
  emitter.emit('customer:admin_notification', payload);
}

module.exports = {
  initSocket,
  getIO,
  normalizePartnerKey,
  emitPartnerNewOrder,
  emitPartnerOrderUnassigned,
  emitPartnerOrderCancelled,
  emitOrderStatusUpdated,
  emitOrderMessage,
  emitTrackingUpdate,
  emitCustomerPartnerAvailable,
  emitOfferStockUpdated,
  emitCustomerAdminNotification
};
