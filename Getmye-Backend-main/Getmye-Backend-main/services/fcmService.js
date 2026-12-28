const fs = require('fs');
const path = require('path');
const Profile = require('../models/Profile');
const DeliveryPerson = require('../models/DeliveryPerson');
const { buildPartnerIdVariants, buildPhoneVariants } = require('../utils/idVariants');

const DEFAULT_ALERTS_CHANNEL = 'getmye_alerts_v2';
const ORDER_ALARM_CHANNEL = 'getmye_order_alarm_high_v7';
const INVALID_TOKEN_CODES = new Set([
  'messaging/registration-token-not-registered',
  'messaging/invalid-registration-token',
  'messaging/invalid-argument'
]);

let messagingInstance = null;
let fcmInitialized = false;
let fcmDisabled = false;

function loadServiceAccountCredential() {
  const rawJson = (process.env.FIREBASE_SERVICE_ACCOUNT_JSON || '').trim();
  if (rawJson) {
    try {
      const parsed = JSON.parse(rawJson);
      if (parsed && parsed.project_id && parsed.private_key && parsed.client_email) {
        return parsed;
      }
    } catch (_) {
      try {
        const decoded = Buffer.from(rawJson, 'base64').toString('utf8');
        const parsed = JSON.parse(decoded);
        if (parsed && parsed.project_id && parsed.private_key && parsed.client_email) {
          return parsed;
        }
      } catch (e) {
        console.warn('⚠️ [FCM] Failed to parse FIREBASE_SERVICE_ACCOUNT_JSON:', e.message);
      }
    }
  }

  const candidatePaths = [
    process.env.FIREBASE_SERVICE_ACCOUNT_PATH,
    path.join(__dirname, '..', 'firebase-service-account.json')
  ].filter(Boolean);

  for (const filePath of candidatePaths) {
    try {
      if (fs.existsSync(filePath)) {
        const parsed = JSON.parse(fs.readFileSync(filePath, 'utf8'));
        if (parsed && parsed.project_id && parsed.private_key && parsed.client_email) {
          return parsed;
        }
      }
    } catch (e) {
      console.warn(`⚠️ [FCM] Failed to load service account from ${filePath}:`, e.message);
    }
  }

  return null;
}

function getMessaging() {
  if (fcmDisabled) return null;
  if (fcmInitialized && messagingInstance) {
    return messagingInstance;
  }

  try {
    const { getApps, initializeApp, cert } = require('firebase-admin/app');
    const { getMessaging: getFirebaseMessaging } = require('firebase-admin/messaging');
    const credentialObj = loadServiceAccountCredential();
    if (!credentialObj) {
      console.warn('⚠️ [FCM] No Firebase service account configured. Push notifications disabled (app continues normally).');
      fcmDisabled = true;
      return null;
    }

    const existingApps = getApps();
    const app = existingApps.length > 0
      ? existingApps[0]
      : initializeApp({ credential: cert(credentialObj) });

    messagingInstance = getFirebaseMessaging(app);
    fcmInitialized = true;
    console.log(`✅ [FCM] Firebase Admin initialized for project: ${credentialObj.project_id}`);
    return messagingInstance;
  } catch (err) {
    console.warn('⚠️ [FCM] Initialization failed (non-fatal):', err.message);
    fcmDisabled = true;
    return null;
  }
}

function stringifyData(data = {}) {
  const result = {};
  for (const [k, v] of Object.entries(data)) {
    if (v === undefined || v === null) continue;
    result[k] = typeof v === 'string' ? v : JSON.stringify(v);
  }
  return result;
}

function collectDocTokens(docs) {
  const set = new Set();
  for (const doc of docs || []) {
    if (!doc) continue;
    if (Array.isArray(doc.fcm_tokens)) {
      for (const t of doc.fcm_tokens) {
        const clean = (t || '').toString().trim();
        if (clean) set.add(clean);
      }
    }
    const single = (doc.fcm_token || '').toString().trim();
    if (single) set.add(single);
  }
  return Array.from(set);
}

async function cleanupInvalidTokens(model, invalidTokens) {
  if (!invalidTokens || invalidTokens.length === 0) return;
  try {
    await model.updateMany(
      { $or: [{ fcm_tokens: { $in: invalidTokens } }, { fcm_token: { $in: invalidTokens } }] },
      { $pull: { fcm_tokens: { $in: invalidTokens } } }
    );
    await model.updateMany(
      { fcm_token: { $in: invalidTokens } },
      { $set: { fcm_token: null } }
    );
  } catch (_) {}
}

async function sendMulticast({
  tokens,
  title,
  body,
  data = {},
  channelId = DEFAULT_ALERTS_CHANNEL,
  sound = 'default',
  tag = null,
  isAlarm = false,
  ownerModel = null
}) {
  if (!Array.isArray(tokens) || tokens.length === 0) return false;
  const messaging = getMessaging();
  if (!messaging) return false;

  const uniqueTokens = Array.from(new Set(tokens.map((t) => (t || '').toString().trim()).filter(Boolean)));
  if (uniqueTokens.length === 0) return false;

  const safeTitle = (title || 'Getmye').toString().trim();
  const safeBody = (body || '').toString().trim();
  const stringData = stringifyData({
    ...data,
    title: safeTitle,
    body: safeBody,
    channel_id: channelId,
    is_alarm: isAlarm ? 'true' : 'false'
  });

  const androidNotification = {
    channelId,
    icon: 'ic_notification',
    color: '#142B4A',
    sound: sound || 'default',
    priority: isAlarm ? 'max' : 'high',
    visibility: 'public'
  };
  if (tag) {
    androidNotification.tag = tag.toString().slice(0, 64);
  }

  const messageBase = {
    notification: {
      title: safeTitle,
      body: safeBody
    },
    data: stringData,
    android: {
      priority: 'high',
      ttl: isAlarm ? 60 * 1000 : 24 * 60 * 60 * 1000,
      notification: androidNotification
    },
    apns: {
      headers: {
        'apns-priority': '10'
      },
      payload: {
        aps: {
          alert: {
            title: safeTitle,
            body: safeBody
          },
          sound: isAlarm ? 'order_alarm.mp3' : 'default',
          'content-available': 1
        }
      }
    }
  };

  try {
    const chunkSize = 500;
    const invalidTokens = [];
    for (let i = 0; i < uniqueTokens.length; i += chunkSize) {
      const chunk = uniqueTokens.slice(i, i + chunkSize);
      const response = await messaging.sendEachForMulticast({
        tokens: chunk,
        ...messageBase
      });
      if (response.failureCount > 0 && Array.isArray(response.responses)) {
        response.responses.forEach((resp, idx) => {
          if (!resp.success && resp.error && INVALID_TOKEN_CODES.has(resp.error.code)) {
            invalidTokens.push(chunk[idx]);
          }
        });
      }
    }
    if (invalidTokens.length > 0 && ownerModel) {
      cleanupInvalidTokens(ownerModel, invalidTokens).catch(() => {});
    }
    return true;
  } catch (err) {
    console.warn('⚠️ [FCM] sendMulticast error (non-fatal):', err.message);
    return false;
  }
}

async function getCustomerTokens({ userId, phone }) {
  const orList = [];
  const cleanUserId = (userId || '').toString().trim();
  if (cleanUserId) {
    orList.push({ user_id: cleanUserId });
    const phoneFromId = buildPhoneVariants(cleanUserId);
    if (phoneFromId.length > 0) orList.push({ mobile_number: { $in: phoneFromId } });
  }
  const cleanPhone = (phone || '').toString().trim();
  if (cleanPhone) {
    const phoneVars = buildPhoneVariants(cleanPhone);
    if (phoneVars.length > 0) {
      orList.push({ mobile_number: { $in: phoneVars } });
    }
  }
  if (orList.length === 0) return [];
  const docs = await Profile.find({ $or: orList }).select('fcm_token fcm_tokens').lean();
  return collectDocTokens(docs);
}

async function getPartnerTokens(partnerId) {
  const cleanId = (partnerId || '').toString().trim();
  if (!cleanId) return [];
  const idVars = buildPartnerIdVariants(cleanId);
  const phoneVars = buildPhoneVariants(cleanId);
  const orList = [];
  if (idVars.length > 0) orList.push({ DP_id: { $in: idVars } });
  if (phoneVars.length > 0) orList.push({ mobile_number: { $in: phoneVars } });
  if (orList.length === 0) return [];
  const docs = await DeliveryPerson.find({ $or: orList }).select('fcm_token fcm_tokens').lean();
  return collectDocTokens(docs);
}

async function sendToCustomer({ userId, phone, title, body, data = {}, tag = null }) {
  try {
    const tokens = await getCustomerTokens({ userId, phone });
    if (tokens.length === 0) return false;
    return await sendMulticast({
      tokens,
      title,
      body,
      data,
      channelId: DEFAULT_ALERTS_CHANNEL,
      sound: 'default',
      tag,
      isAlarm: false,
      ownerModel: Profile
    });
  } catch (err) {
    console.warn('⚠️ [FCM] sendToCustomer error (non-fatal):', err.message);
    return false;
  }
}

async function sendToPartner({
  partnerId,
  title,
  body,
  data = {},
  channelId = DEFAULT_ALERTS_CHANNEL,
  sound = 'default',
  tag = null,
  isAlarm = false
}) {
  try {
    const tokens = await getPartnerTokens(partnerId);
    if (tokens.length === 0) return false;
    return await sendMulticast({
      tokens,
      title,
      body,
      data,
      channelId,
      sound,
      tag,
      isAlarm,
      ownerModel: DeliveryPerson
    });
  } catch (err) {
    console.warn('⚠️ [FCM] sendToPartner error (non-fatal):', err.message);
    return false;
  }
}

const recentPartnerOrderPushes = new Map();
const PARTNER_ORDER_PUSH_DEDUP_MS = 60 * 1000;

async function sendPartnerNewOrderPush(partnerId, order) {
  if (!partnerId || !order || !order.order_id) return false;
  const orderId = order.order_id.toString();
  const partnerKey = partnerId.toString().trim().toLowerCase().replace(/[^0-9]/g, '').replace(/^0+/, '') || partnerId.toString().trim().toLowerCase();
  const dedupKey = `${partnerKey}:${orderId.toUpperCase()}`;
  const nowMs = Date.now();
  // Prune stale entries
  for (const [k, ts] of recentPartnerOrderPushes.entries()) {
    if (nowMs - ts >= PARTNER_ORDER_PUSH_DEDUP_MS) {
      recentPartnerOrderPushes.delete(k);
    }
  }
  const prevSentMs = recentPartnerOrderPushes.get(dedupKey);
  if (prevSentMs && (nowMs - prevSentMs) < PARTNER_ORDER_PUSH_DEDUP_MS) {
    return false;
  }
  recentPartnerOrderPushes.set(dedupKey, nowMs);

  const item = (order.item_name || 'Food Order').toString().trim();
  const budget = Number(order.budget) > 0 ? ` (₹${Math.round(Number(order.budget))})` : '';
  const cName = (order.customer_name || 'Customer').toString().trim();
  const addr = (order.delivery_address || '').toString().trim();
  const body = `Item: ${item}${budget} • ${cName}${addr ? `\n📍 ${addr}` : ''}\n⚡ New order waiting! Tap to accept now.`;

  return await sendToPartner({
    partnerId,
    title: `🚨 NEW DELIVERY ORDER: #${orderId}`,
    body,
    data: {
      type: 'partner_new_order',
      order_id: orderId,
      item_name: item,
      customer_name: cName,
      delivery_address: addr,
      budget: Number(order.budget) || 0
    },
    channelId: ORDER_ALARM_CHANNEL,
    sound: 'order_alarm',
    tag: `new_order_${orderId}`,
    isAlarm: true
  });
}

async function sendPartnerOrderCancelledPush(partnerId, order) {
  if (!partnerId || !order || !order.order_id) return false;
  const orderId = order.order_id.toString();
  const cancelledBy = (order.cancelled_by || '').toString().trim().toLowerCase();
  const isAdmin = cancelledBy === 'admin';
  const reason = (order.cancel_reason || (isAdmin ? 'Order was cancelled by admin' : 'Order was cancelled by customer')).toString();

  return await sendToPartner({
    partnerId,
    title: isAdmin ? '🚨 Order Cancelled by Admin!' : '🚨 Order Cancelled!',
    body: `Order ${orderId} was cancelled. Reason: ${reason}`,
    data: {
      type: 'partner_order_cancelled',
      order_id: orderId,
      cancel_reason: reason,
      cancelled_by: cancelledBy
    },
    tag: `partner_cancel_${orderId}`
  });
}

async function sendCustomerOrderStatusPush(order, extra = {}) {
  if (!order || !order.order_id) return false;
  const orderId = order.order_id.toString();
  const status = (order.status || '').toString().toLowerCase().trim();
  const event = (extra.event || '').toString().toLowerCase().trim();
  const pName = (order.partner_name || 'Delivery Partner').toString().trim();
  const pPhone = (order.partner_phone || '').toString().trim();
  const phoneInfo = pPhone ? ` (Contact: ${pPhone})` : '';
  const gTot = Number(order.grand_total || order.total_amount || 0);
  const amountText = gTot > 0 ? ` (₹${Math.round(gTot)})` : '';

  let title = null;
  let body = null;
  let pushType = null;
  let tag = null;

  if (status === 'queued_accepted' && event === 'accepted') {
    pushType = 'order_accepted';
    title = '🛵 Delivery Partner Assigned!';
    body = `${pName}${phoneInfo} has been assigned to your order #${orderId}. Please wait until their previous order is completed.`;
    tag = `order_accepted_${orderId}`;
  } else if (event === 'accepted' || (status === 'accepted' && !event)) {
    pushType = 'order_accepted';
    title = '🎉 Delivery Partner Assigned!';
    body = `${pName}${phoneInfo} has accepted your order #${orderId} and is heading to the store.`;
    tag = `order_accepted_${orderId}`;
  } else if (event === 'bill_sent' || (status === 'bill_sent' && event !== 'assigned' && event !== 'cancelled' && event !== 'checklist_updated' && event !== 'price_range_sent' && event !== 'price_range_responded' && event !== 'arrived_at_location')) {
    pushType = 'bill_sent';
    title = `🧾 Order Confirmed & Bill Sent${amountText}`;
    body = `${pName} has confirmed your order and sent the bill${amountText} for Order #${orderId}. Tap to verify and proceed to pay!`;
    tag = `bill_sent_${orderId}`;
  } else if (event === 'payment_success' || event === 'paid') {
    const methodStr = order.payment_method ? ` via ${order.payment_method}` : '';
    const otpStr = order.cod_otp ? ` Share Delivery OTP ${order.cod_otp} with your partner upon food arrival.` : ' Your delivery partner will hand over your order shortly.';
    pushType = 'payment_success';
    title = `✅ Payment Successful: ₹${Math.round(gTot)}`;
    body = `Payment of ₹${Math.round(gTot)}${methodStr} was successful for Order #${orderId}.${otpStr}`;
    tag = `payment_success_${orderId}`;
  } else if (event === 'delivered' || ((status === 'delivered' || status === 'completed') && !event)) {
    pushType = 'delivered';
    title = '🎉 Order Delivered Successfully!';
    body = `${pName} has delivered your order #${orderId}. Enjoy your meal! Thank you for choosing GETMYE.`;
    tag = `delivered_${orderId}`;
  } else if (event === 'cancelled' || (status === 'cancelled' && !event)) {
    const reason = (order.cancel_reason || 'Order was cancelled').toString();
    const reasonLower = reason.toLowerCase();
    const cancelledBy = (order.cancelled_by || '').toString().toLowerCase();
    const isNoPartner =
      cancelledBy === 'system_no_partner' ||
      reasonLower.includes('zero_online') ||
      reasonLower.includes('all_busy') ||
      reasonLower.includes('no_partner') ||
      reasonLower.includes('no delivery partner') ||
      reasonLower.includes('partners busy') ||
      reasonLower.includes('partner unavailable');

    if (isNoPartner) {
      const isBusy = reasonLower.includes('busy');
      pushType = 'no_partner';
      title = isBusy ? 'All Delivery Partners Busy' : 'No Delivery Partners Available';
      body = reasonLower.includes('zero_online')
        ? 'No delivery partners are currently online in your area. We will notify you as soon as a delivery partner becomes available.'
        : isBusy
          ? 'All our delivery partners are currently busy with ongoing deliveries. We will notify you once a partner becomes available.'
          : 'None of our delivery partners were able to accept your order right now. We will notify you as soon as a delivery partner becomes available.';
      tag = `no_partner_${orderId}`;
    } else {
      pushType = 'cancelled';
      title = '🚨 Order Cancelled';
      body = `Order #${orderId} was cancelled: ${reason}`;
      tag = `cancelled_${orderId}`;
    }
  } else {
    return false;
  }

  return await sendToCustomer({
    userId: order.user_id,
    phone: order.customer_phone,
    title,
    body,
    data: {
      type: pushType,
      order_id: orderId,
      status
    },
    tag
  });
}

async function sendOrderMessagePush(orderId, message, orderDoc = null) {
  if (!orderId || !message || !orderDoc) return false;
  const sender = (message.sender || '').toString().toLowerCase().trim();
  const text = (message.text || '').toString().trim();
  if (!text) return false;
  const tsPart = (message.timestamp || message.time || Date.now()).toString().replace(/[^a-zA-Z0-9]/g, '').slice(-12);
  const chatTag = `chat_${orderId}_${sender}_${tsPart}`.slice(0, 64);

  if (sender === 'partner') {
    const pName = (orderDoc.partner_name || 'Delivery Partner').toString().trim();
    return await sendToCustomer({
      userId: orderDoc.user_id,
      phone: orderDoc.customer_phone,
      title: `💬 Message from ${pName}`,
      body: text,
      data: {
        type: 'chat_message',
        order_id: orderId.toString(),
        sender: 'partner'
      },
      tag: chatTag
    });
  } else if (sender === 'customer') {
    const cName = (orderDoc.customer_name || 'Customer').toString().trim();
    return await sendToPartner({
      partnerId: orderDoc.partner_id,
      title: `💬 Message from ${cName}`,
      body: text,
      data: {
        type: 'chat_message',
        order_id: orderId.toString(),
        sender: 'customer'
      },
      tag: chatTag
    });
  }
  return false;
}

async function sendCustomerPartnerAvailablePush(recipientId, payload = {}) {
  const title = (payload.title || '🛵 Delivery Partner Available Now!').toString();
  const body = (payload.message || 'A delivery partner is now available! Tap to continue your previous order.').toString();
  const nId = (payload.notification_id || '').toString();
  return await sendToCustomer({
    userId: recipientId,
    phone: recipientId,
    title,
    body,
    data: {
      type: 'partner_available',
      notification_id: nId,
      order_id: (payload.order_id || '').toString(),
      order_snapshot: payload.order_snapshot || {}
    },
    tag: nId ? `partner_avail_${nId}` : 'partner_avail'
  });
}

async function sendCustomerAdminNotificationPush(userId, phone, payload = {}) {
  const title = (payload.title || 'Getmye Update').toString();
  const body = (payload.message || '').toString();
  const nId = (payload.notification_id || '').toString();
  return await sendToCustomer({
    userId,
    phone,
    title,
    body,
    data: {
      type: payload.type || 'admin_scheduled',
      notification_id: nId
    },
    tag: nId ? `admin_${nId}` : null
  });
}

module.exports = {
  getMessaging,
  sendMulticast,
  sendToCustomer,
  sendToPartner,
  sendPartnerNewOrderPush,
  sendPartnerOrderCancelledPush,
  sendCustomerOrderStatusPush,
  sendOrderMessagePush,
  sendCustomerPartnerAvailablePush,
  sendCustomerAdminNotificationPush
};
