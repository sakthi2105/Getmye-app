const Profile = require('../models/Profile');
const DeliveryPerson = require('../models/DeliveryPerson');
const AppSchedule = require('../models/AppSchedule');
const { buildPartnerIdVariants, buildPhoneVariants } = require('./idVariants');

const DEFAULT_TESTER_PHONES = [
  '7448465021',
  '8754805750',
  '9787163367',
  '9025583122',
  '8825903120',
  '6380271997',
  '9940474220',
  '6385912092'
];

/**
 * Normalizes any phone string to its last 10 digits (e.g. "+91 74484 65021" -> "7448465021").
 */
function normalizePhone10(rawPhone) {
  const digits = (rawPhone || '').toString().replace(/\D/g, '');
  if (digits.length < 10) return '';
  return digits.slice(-10);
}

/**
 * Returns the active set of normalized 10-digit tester mobile numbers.
 * Can be disabled via ENABLE_TESTER_MODE=false or overridden via TESTER_PHONES in .env.
 */
function getTesterPhoneSet() {
  const enabledFlag = (process.env.ENABLE_TESTER_MODE || 'true').toString().trim().toLowerCase();
  if (enabledFlag === 'false' || enabledFlag === '0' || enabledFlag === 'no') {
    return new Set();
  }

  const rawEnv = (process.env.TESTER_PHONES || '').toString().trim();
  const sourceList = rawEnv
    ? rawEnv.split(',').map(s => s.trim()).filter(Boolean)
    : DEFAULT_TESTER_PHONES;

  const set = new Set();
  for (const item of sourceList) {
    const norm = normalizePhone10(item);
    if (norm) set.add(norm);
  }
  return set;
}

function isTesterPhone(rawPhone) {
  const norm = normalizePhone10(rawPhone);
  if (!norm) return false;
  return getTesterPhoneSet().has(norm);
}

function getTesterPhoneVariantsList() {
  const all = new Set();
  for (const ten of getTesterPhoneSet()) {
    for (const v of buildPhoneVariants(ten)) {
      all.add(v);
    }
  }
  return Array.from(all);
}

/**
 * Checks whether a customer (by phone and/or user_id) belongs to the tester whitelist.
 */
async function isTesterCustomer({ userId, phone } = {}) {
  if (isTesterPhone(phone) || isTesterPhone(userId)) {
    return true;
  }

  const cleanUserId = (userId || '').toString().trim();
  if (!cleanUserId || cleanUserId === 'usr_001' || cleanUserId === 'guest') {
    return false;
  }

  try {
    const profile = await Profile.findOne({ user_id: cleanUserId })
      .select('mobile_number')
      .lean();
    if (profile && isTesterPhone(profile.mobile_number)) {
      return true;
    }
  } catch (_) {}

  return false;
}

/**
 * Checks whether a delivery partner (by DP_id and/or phone) belongs to the tester whitelist.
 */
async function isTesterPartner({ partnerId, partnerPhone } = {}) {
  if (isTesterPhone(partnerPhone) || isTesterPhone(partnerId)) {
    return true;
  }

  const cleanPartnerId = (partnerId || '').toString().trim();
  if (!cleanPartnerId) {
    return false;
  }

  try {
    const dp = await DeliveryPerson.findOne({
      $or: [
        { DP_id: { $in: buildPartnerIdVariants(cleanPartnerId) } },
        { mobile_number: { $in: buildPhoneVariants(cleanPartnerId) } }
      ]
    })
      .select('mobile_number')
      .lean();
    if (dp && isTesterPhone(dp.mobile_number)) {
      return true;
    }
  } catch (_) {}

  return false;
}

/**
 * Evaluates the current public operational schedule without circular route imports.
 */
async function isPublicStoreOnline() {
  try {
    const schedule = await AppSchedule.findOne({ schedule_id: 'DEFAULT_SCHEDULE' }).lean();
    if (!schedule) return false;
    const { evaluateSchedule } = require('../routes/appSchedule');
    if (typeof evaluateSchedule === 'function') {
      return evaluateSchedule(schedule).isOnline === true;
    }
    return schedule.manual_override === 'always_online';
  } catch (_) {
    return false;
  }
}

module.exports = {
  DEFAULT_TESTER_PHONES,
  normalizePhone10,
  getTesterPhoneSet,
  isTesterPhone,
  getTesterPhoneVariantsList,
  isTesterCustomer,
  isTesterPartner,
  isPublicStoreOnline
};
