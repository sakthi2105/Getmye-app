const OfferBanner = require('../models/OfferBanner');
const { buildPhoneVariants } = require('../utils/idVariants');
const { emitOfferStockUpdated } = require('./socketService');

const DEFAULT_DAILY_OFFER_STOCK = 25;

/**
 * Returns today's Indian Standard Time (IST, UTC+05:30) date key and UTC window,
 * plus seconds remaining until next 12:00 AM IST midnight.
 */
function getISTDayWindow(now = new Date()) {
  const formatter = new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Asia/Kolkata',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    second: '2-digit',
    hour12: false
  });
  const parts = formatter.formatToParts(now);
  const map = {};
  for (const p of parts) {
    if (p.type !== 'literal') map[p.type] = p.value;
  }

  let hour = parseInt(map.hour, 10) || 0;
  if (hour === 24) hour = 0;
  const minute = parseInt(map.minute, 10) || 0;
  const second = parseInt(map.second, 10) || 0;

  const dateKey = `${map.year}-${map.month}-${map.day}`;
  const startOfDayUtc = new Date(`${dateKey}T00:00:00.000+05:30`);
  const endOfDayUtc = new Date(`${dateKey}T23:59:59.999+05:30`);
  const elapsedSecToday = hour * 3600 + minute * 60 + second;
  const secondsUntilMidnightIst = Math.max(1, 86400 - elapsedSecToday);

  return {
    dateKey,
    startOfDayUtc,
    endOfDayUtc,
    secondsUntilMidnightIst
  };
}

/**
 * Checks whether an order document is a welcome / daily offer order.
 */
function isWelcomeOfferOrderDoc(orderDoc) {
  if (!orderDoc) return false;
  return (
    orderDoc.is_welcome_offer === true ||
    orderDoc.order_type === 'welcome_offer' ||
    (typeof orderDoc.item_name === 'string' && /welcome\s*offer|crushing\s*offer/i.test(orderDoc.item_name))
  );
}

/**
 * Builds a MongoDB query matching a customer's user_id and/or phone number.
 */
function buildCustomerFilter(userId, mobile) {
  const orList = [];
  const cleanUserId = (userId || '').toString().trim();
  const cleanMobile = (mobile || '').toString().trim();

  if (cleanUserId && cleanUserId !== 'usr_001' && cleanUserId !== 'guest') {
    orList.push({ user_id: cleanUserId });
  }
  if (cleanMobile) {
    const phoneVariants = buildPhoneVariants(cleanMobile);
    orList.push({ user_id: { $in: phoneVariants } });
    orList.push({ customer_phone: { $in: phoneVariants } });
  }

  if (orList.length === 0 && cleanUserId && cleanUserId !== 'usr_001' && cleanUserId !== 'guest') {
    orList.push({ user_id: cleanUserId });
  }
  return orList.length > 0 ? { $or: orList } : null;
}

/**
 * Checks if the customer has already completed (delivered/completed) at least one
 * order during the current IST day (resets every day at 12:00 AM IST).
 */
async function hasCustomerCompletedOrderToday(OrderModel, userId, mobile) {
  const { dateKey, startOfDayUtc, endOfDayUtc, secondsUntilMidnightIst } = getISTDayWindow();
  const customerFilter = buildCustomerFilter(userId, mobile);
  if (!customerFilter) {
    return {
      hasCompletedToday: false,
      dateKey,
      secondsUntilMidnightIst,
      completedOrderId: null
    };
  }

  const completedOrder = await OrderModel.findOne({
    $and: [
      customerFilter,
      { is_test_order: { $ne: true } },
      { status: { $in: ['delivered', 'completed'] } },
      {
        $or: [
          { delivered_at: { $gte: startOfDayUtc, $lte: endOfDayUtc } },
          {
            $and: [
              { $or: [{ delivered_at: null }, { delivered_at: { $exists: false } }] },
              { created_at: { $gte: startOfDayUtc, $lte: endOfDayUtc } }
            ]
          }
        ]
      }
    ]
  })
    .select('order_id status delivered_at created_at')
    .sort({ created_at: -1 })
    .lean();

  return {
    hasCompletedToday: Boolean(completedOrder),
    dateKey,
    secondsUntilMidnightIst,
    completedOrderId: completedOrder ? completedOrder.order_id : null
  };
}

/**
 * Returns the active OfferBanner, automatically refreshing its stock_remaining
 * back to daily_stock_limit (default 25) when the IST date rolls over at 12:00 AM IST.
 * Between 12:00 AM and 11:59 PM IST on the same date, the remaining stock count
 * for that date is preserved and returned.
 */
async function getActiveOfferBannerForToday() {
  const { dateKey } = getISTDayWindow();
  const activeBanner = await OfferBanner.findOne({ is_active: true }).sort({ updated_at: -1 }).lean();
  if (!activeBanner) {
    return null;
  }

  if (activeBanner.stock_date === dateKey) {
    return activeBanner;
  }

  const dailyLimit =
    Number.isFinite(Number(activeBanner.daily_stock_limit)) && Number(activeBanner.daily_stock_limit) > 0
      ? Number(activeBanner.daily_stock_limit)
      : DEFAULT_DAILY_OFFER_STOCK;

  // Atomic conditional update so concurrent requests at 12:00 AM IST only reset once
  const resetBanner = await OfferBanner.findOneAndUpdate(
    {
      _id: activeBanner._id,
      stock_date: { $ne: dateKey }
    },
    {
      $set: {
        stock_remaining: dailyLimit,
        total_stock: dailyLimit,
        daily_stock_limit: dailyLimit,
        stock_date: dateKey
      }
    },
    { returnDocument: 'after' }
  ).lean();

  if (resetBanner) {
    console.log(`🔄 [Offer Stock] New IST day (${dateKey}). Refreshed banner ${resetBanner.banner_id} holding count to ${resetBanner.stock_remaining}`);
    return resetBanner;
  }

  // Another concurrent request already updated stock_date to today
  return await OfferBanner.findById(activeBanner._id).lean();
}

const OFFER_STOCK_DECREMENT_STATUSES = [
  'accepted',
  'queued_accepted',
  'purchasing_food',
  'bill_sent',
  'picked_up',
  'in_transit',
  'delivered',
  'completed'
];

/**
 * Atomically decrements the active OfferBanner's stock_remaining once when a
 * welcome/daily offer order is accepted by a delivery partner (also handles
 * later active/completed statuses as an idempotent fallback for in-flight orders).
 * Uses offer_stock_decremented on Order to guarantee idempotency across endpoints.
 */
async function decrementOfferStockForAcceptedOrder(OrderModel, orderId) {
  if (!orderId) return null;

  const claimedOrder = await OrderModel.findOneAndUpdate(
    {
      order_id: orderId,
      status: { $in: OFFER_STOCK_DECREMENT_STATUSES },
      offer_stock_decremented: { $ne: true },
      $or: [
        { is_welcome_offer: true },
        { order_type: 'welcome_offer' },
        { item_name: /welcome\s*offer|crushing\s*offer/i }
      ]
    },
    { $set: { offer_stock_decremented: true } },
    { returnDocument: 'before' }
  ).lean();

  if (!claimedOrder) {
    return null;
  }

  // Only the free/welcome offer order itself (1 unit) counts toward Holding On stock;
  // additional paid items added later via "Add Item" must not reduce offer stock.
  const qty = 1;
  const activeBanner = await getActiveOfferBannerForToday();
  if (!activeBanner) {
    return null;
  }

  const currentStock = Math.max(0, Number(activeBanner.stock_remaining) || 0);
  const dec = Math.min(currentStock, qty);
  if (dec > 0) {
    const updated = await OfferBanner.findOneAndUpdate(
      { _id: activeBanner._id, stock_remaining: { $gte: dec } },
      { $inc: { stock_remaining: -dec } },
      { returnDocument: 'after' }
    ).lean();
    if (updated) {
      console.log(`📉 [Offer Stock] Order #${orderId} (${claimedOrder.status}) decremented active banner ${updated.banner_id} stock_remaining by ${dec} -> ${updated.stock_remaining}`);
      emitOfferStockUpdated(updated);
      return updated;
    }
  }

  // Fallback clamp to 0 if concurrent update reduced stock below dec
  const clamped = await OfferBanner.findOneAndUpdate(
    { _id: activeBanner._id },
    { $set: { stock_remaining: 0 } },
    { returnDocument: 'after' }
  ).lean();
  if (clamped) {
    emitOfferStockUpdated(clamped);
  }
  return clamped;
}

/**
 * Atomically restores 1 unit to the active OfferBanner's stock_remaining if an
 * already-decremented welcome/daily offer order is cancelled on the same IST day.
 */
async function restoreOfferStockForCancelledOrder(OrderModel, orderId) {
  if (!orderId) return null;

  const cancelledOrder = await OrderModel.findOneAndUpdate(
    {
      order_id: orderId,
      status: 'cancelled',
      offer_stock_decremented: true
    },
    { $set: { offer_stock_decremented: false } },
    { returnDocument: 'before' }
  ).lean();

  if (!cancelledOrder) {
    return null;
  }

  const { dateKey } = getISTDayWindow();
  const acceptedRef = cancelledOrder.accepted_at || cancelledOrder.created_at;
  if (acceptedRef && getISTDayWindow(new Date(acceptedRef)).dateKey !== dateKey) {
    console.log(`ℹ️ [Offer Stock] Cancelled order #${orderId} was from a previous IST day; skipping restore.`);
    return null;
  }

  const activeBanner = await getActiveOfferBannerForToday();
  if (!activeBanner || activeBanner.stock_date !== dateKey) {
    return null;
  }

  const maxStock = Math.max(
    Number(activeBanner.total_stock) || 0,
    Number(activeBanner.daily_stock_limit) || 0,
    DEFAULT_DAILY_OFFER_STOCK
  );
  const currentStock = Math.max(0, Number(activeBanner.stock_remaining) || 0);
  if (currentStock >= maxStock) {
    return activeBanner;
  }

  const updated = await OfferBanner.findOneAndUpdate(
    { _id: activeBanner._id, stock_date: dateKey, stock_remaining: { $lt: maxStock } },
    { $inc: { stock_remaining: 1 } },
    { returnDocument: 'after' }
  ).lean();

  if (updated) {
    console.log(`📈 [Offer Stock] Order #${orderId} cancelled. Restored active banner ${updated.banner_id} stock_remaining by 1 -> ${updated.stock_remaining}`);
    emitOfferStockUpdated(updated);
  }
  return updated;
}

module.exports = {
  DEFAULT_DAILY_OFFER_STOCK,
  OFFER_STOCK_DECREMENT_STATUSES,
  getISTDayWindow,
  isWelcomeOfferOrderDoc,
  hasCustomerCompletedOrderToday,
  getActiveOfferBannerForToday,
  decrementOfferStockForAcceptedOrder,
  decrementOfferStockForCompletedOrder: decrementOfferStockForAcceptedOrder,
  restoreOfferStockForCancelledOrder
};
