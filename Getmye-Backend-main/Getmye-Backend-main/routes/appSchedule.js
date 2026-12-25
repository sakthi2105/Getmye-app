const express = require('express');
const router = express.Router();
const AppSchedule = require('../models/AppSchedule');
const cache = require('../utils/cache');

const SCHEDULE_CACHE_KEY = 'appSchedule:default';
const SCHEDULE_CACHE_TTL_MS = 60 * 1000;
const { isTesterCustomer } = require('../utils/testerWhitelist');

// Helper to get current Indian Standard Time (IST) components
function getISTTime(now = new Date()) {
  const options = {
    timeZone: 'Asia/Kolkata',
    hour12: false,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    second: '2-digit'
  };
  const parts = new Intl.DateTimeFormat('en-CA', options).formatToParts(now);
  let year = '1970', month = '01', day = '01';
  let h = 0, m = 0, s = 0;
  for (const p of parts) {
    if (p.type === 'year') year = p.value;
    if (p.type === 'month') month = p.value;
    if (p.type === 'day') day = p.value;
    if (p.type === 'hour') h = parseInt(p.value, 10);
    if (p.type === 'minute') m = parseInt(p.value, 10);
    if (p.type === 'second') s = parseInt(p.value, 10);
  }
  if (h === 24) h = 0;
  return {
    year,
    month,
    day,
    dateString: `${year}-${month}-${day}`,
    hours: h,
    minutes: m,
    seconds: s,
    totalSeconds: h * 3600 + m * 60 + s,
    timeString: `${String(h).padStart(2, '0')}:${String(m).padStart(2, '0')}`
  };
}

function normalizeDateStr(val) {
  if (!val || typeof val !== 'string') return '';
  const trimmed = val.trim();
  return /^\d{4}-\d{2}-\d{2}$/.test(trimmed) ? trimmed : '';
}

function normalizeTimeStr(val) {
  if (!val || typeof val !== 'string') return '';
  const trimmed = val.trim();
  const match = trimmed.match(/^(\d{1,2}):(\d{2})$/);
  if (!match) return '';
  const h = parseInt(match[1], 10);
  const m = parseInt(match[2], 10);
  if (h < 0 || h > 23 || m < 0 || m > 59) return '';
  return `${String(h).padStart(2, '0')}:${String(m).padStart(2, '0')}`;
}

function addDaysToDateStr(dateStr, days) {
  const [y, m, d] = dateStr.split('-').map(n => parseInt(n, 10));
  const utc = new Date(Date.UTC(y, m - 1, d + days));
  const yy = utc.getUTCFullYear();
  const mm = String(utc.getUTCMonth() + 1).padStart(2, '0');
  const dd = String(utc.getUTCDate()).padStart(2, '0');
  return `${yy}-${mm}-${dd}`;
}

function istDateTimeToEpochMs(dateStr, timeStr) {
  const parts = (timeStr || '00:00').trim().split(':');
  const hh = String(parseInt(parts[0], 10) || 0).padStart(2, '0');
  const mm = String(parseInt(parts[1], 10) || 0).padStart(2, '0');
  return Date.parse(`${dateStr}T${hh}:${mm}:00+05:30`);
}

function parseTimeToSeconds(timeStr) {
  if (!timeStr || typeof timeStr !== 'string') return 0;
  const parts = timeStr.trim().split(':');
  const h = parseInt(parts[0], 10) || 0;
  const m = parseInt(parts[1], 10) || 0;
  return h * 3600 + m * 60;
}

function evaluateSchedule(schedule, now = new Date()) {
  const ist = getISTTime(now);
  const currDate = ist.dateString;
  const currSec = ist.totalSeconds;
  const nowMs = now.getTime();

  const startDate = normalizeDateStr(schedule.start_date);
  const endDate = normalizeDateStr(schedule.end_date);
  const startTime = normalizeTimeStr(schedule.start_time) || '12:30';
  const endTime = normalizeTimeStr(schedule.end_time); // Optional: '' means no close time
  const startSec = parseTimeToSeconds(startTime);
  const endSec = endTime ? parseTimeToSeconds(endTime) : null;

  const isAfterStart = !startDate || currDate >= startDate;
  const isBeforeEnd = !endDate || currDate <= endDate;
  const isWithinDateRange = isAfterStart && isBeforeEnd;
  let scheduleExpired = Boolean(endDate && currDate > endDate);

  let isWithinWindow = false;
  let secondsUntilClose = 0;
  let secondsUntilOpen = 0;

  if (!endTime) {
    // Open time only (Close time is optional):
    // Offer opens daily at startTime and stays live until midnight / stock ends / manual pause.
    if (isWithinDateRange && currSec >= startSec) {
      isWithinWindow = true;
      secondsUntilClose = 0;
    } else {
      let nextOpenDate;
      if (startDate && currDate < startDate) {
        nextOpenDate = startDate;
      } else if (isWithinDateRange && currSec < startSec) {
        nextOpenDate = currDate;
      } else {
        nextOpenDate = addDaysToDateStr(currDate, 1);
      }

      if (!endDate || nextOpenDate <= endDate) {
        secondsUntilOpen = Math.max(
          0,
          Math.floor((istDateTimeToEpochMs(nextOpenDate, startTime) - nowMs) / 1000)
        );
      } else {
        secondsUntilOpen = 0;
        scheduleExpired = true;
      }
    }
  } else if (startSec <= endSec) {
    if (isWithinDateRange && currSec >= startSec && currSec < endSec) {
      isWithinWindow = true;
      secondsUntilClose = endSec - currSec;
    } else {
      let nextOpenDate;
      if (startDate && currDate < startDate) {
        nextOpenDate = startDate;
      } else if (isWithinDateRange && currSec < startSec) {
        nextOpenDate = currDate;
      } else {
        nextOpenDate = addDaysToDateStr(currDate, 1);
      }

      if (!endDate || nextOpenDate <= endDate) {
        secondsUntilOpen = Math.max(
          0,
          Math.floor((istDateTimeToEpochMs(nextOpenDate, startTime) - nowMs) / 1000)
        );
      } else {
        secondsUntilOpen = 0;
        scheduleExpired = true;
      }
    }
  } else {
    // Overnight window e.g. 23:00 to 02:00
    const prevDate = addDaysToDateStr(currDate, -1);
    const prevInRange = (!startDate || prevDate >= startDate) && (!endDate || prevDate <= endDate);

    if ((isWithinDateRange && currSec >= startSec) || (prevInRange && currSec < endSec)) {
      isWithinWindow = true;
      const closeDate = currSec >= startSec ? addDaysToDateStr(currDate, 1) : currDate;
      secondsUntilClose = Math.max(
        0,
        Math.floor((istDateTimeToEpochMs(closeDate, endTime) - nowMs) / 1000)
      );
    } else {
      let nextOpenDate;
      if (startDate && currDate < startDate) {
        nextOpenDate = startDate;
      } else if (isWithinDateRange && currSec < startSec) {
        nextOpenDate = currDate;
      } else {
        nextOpenDate = addDaysToDateStr(currDate, 1);
      }

      if (!endDate || nextOpenDate <= endDate) {
        secondsUntilOpen = Math.max(
          0,
          Math.floor((istDateTimeToEpochMs(nextOpenDate, startTime) - nowMs) / 1000)
        );
      } else {
        secondsUntilOpen = 0;
        scheduleExpired = true;
      }
    }
  }

  let isOnline = isWithinWindow;
  if (schedule.manual_override === 'always_online') {
    isOnline = true;
  } else if (schedule.manual_override === 'always_offline') {
    isOnline = false;
  } else if (!schedule.is_schedule_enabled) {
    isOnline = true; // If schedule feature disabled, default open
  }

  return {
    ist,
    startDate,
    endDate,
    startTime,
    endTime,
    isWithinDateRange,
    scheduleExpired,
    isOnline,
    secondsUntilClose,
    secondsUntilOpen
  };
}

async function getOrCreateSchedule({ useCache = true } = {}) {
  if (useCache) {
    const cached = cache.get(SCHEDULE_CACHE_KEY);
    if (cached) return cached;
  }
  let schedule = await AppSchedule.findOne({ schedule_id: 'DEFAULT_SCHEDULE' });
  if (!schedule) {
    schedule = new AppSchedule({
      schedule_id: 'DEFAULT_SCHEDULE',
      is_schedule_enabled: true,
      start_date: '',
      end_date: '',
      start_time: '12:30',
      end_time: '12:45',
      manual_override: 'auto',
      offline_title: 'Orders Opening Soon',
      offline_message: "We are accepting today's orders strictly during our scheduled slot. Please check back when the timer reaches zero!"
    });
    await schedule.save();
  }
  const plain = schedule.toObject();
  cache.set(SCHEDULE_CACHE_KEY, plain, SCHEDULE_CACHE_TTL_MS);
  return plain;
}

// GET /api/app-schedule/status - Public check for Customer & Admin
router.get('/status', async (req, res) => {
  try {
    const schedule = await getOrCreateSchedule();
    const evaluated = evaluateSchedule(schedule);
    const reqUserId = (req.query.user_id || req.headers['x-user-id'] || '').toString().trim();
    const reqPhone = (req.query.phone || req.query.mobile || req.headers['x-user-phone'] || '').toString().trim();

    let effectiveOnline = evaluated.isOnline;
    let isTesterBypass = false;
    if (!effectiveOnline && (reqUserId || reqPhone)) {
      isTesterBypass = await isTesterCustomer({ userId: reqUserId, phone: reqPhone });
      if (isTesterBypass) {
        effectiveOnline = true;
      }
    }

    res.json({
      success: true,
      is_online: effectiveOnline,
      public_is_online: evaluated.isOnline,
      is_tester_bypass: isTesterBypass,
      current_time_ist: evaluated.ist.timeString,
      current_date_ist: evaluated.ist.dateString,
      start_date: evaluated.startDate,
      end_date: evaluated.endDate,
      start_time: evaluated.startTime,
      end_time: evaluated.endTime,
      is_within_date_range: evaluated.isWithinDateRange,
      schedule_expired: evaluated.scheduleExpired,
      is_schedule_enabled: schedule.is_schedule_enabled,
      manual_override: schedule.manual_override,
      seconds_until_close: isTesterBypass ? 86400 : evaluated.secondsUntilClose,
      seconds_until_open: isTesterBypass ? 0 : evaluated.secondsUntilOpen,
      public_seconds_until_open: evaluated.secondsUntilOpen,
      offline_title: schedule.offline_title,
      offline_message: schedule.offline_message,
      updated_at: schedule.updated_at
    });
  } catch (err) {
    console.error('Error in /api/app-schedule/status:', err);
    // Non-breaking fallback: allow normal operation if DB check errors out
    res.json({
      success: true,
      is_online: true,
      fallback: true,
      error: err.message
    });
  }
});

// GET /api/app-schedule/config - For Admin UI
router.get('/config', async (req, res) => {
  try {
    const schedule = await getOrCreateSchedule();
    res.json({ success: true, schedule });
  } catch (err) {
    res.status(500).json({ error: 'Failed to fetch schedule config', details: err.message });
  }
});

// POST /api/app-schedule/update - Admin updates schedule
router.post('/update', async (req, res) => {
  try {
    const {
      start_date,
      end_date,
      start_time,
      end_time,
      is_schedule_enabled,
      manual_override,
      offline_title,
      offline_message
    } = req.body;

    let schedule = await AppSchedule.findOne({ schedule_id: 'DEFAULT_SCHEDULE' });
    if (!schedule) {
      await getOrCreateSchedule({ useCache: false });
      schedule = await AppSchedule.findOne({ schedule_id: 'DEFAULT_SCHEDULE' });
    }

    const nextStartDate = start_date !== undefined ? normalizeDateStr(String(start_date)) : normalizeDateStr(schedule.start_date);
    const nextEndDate = end_date !== undefined ? normalizeDateStr(String(end_date)) : normalizeDateStr(schedule.end_date);

    if (nextStartDate && nextEndDate && nextEndDate < nextStartDate) {
      return res.status(400).json({ error: 'End date cannot be earlier than start date' });
    }

    if (start_date !== undefined) schedule.start_date = nextStartDate;
    if (end_date !== undefined) schedule.end_date = nextEndDate;
    if (start_time !== undefined) {
      const normalizedStart = normalizeTimeStr(String(start_time));
      if (!normalizedStart) {
        return res.status(400).json({ error: 'Open time (start_time) is required in HH:mm format' });
      }
      schedule.start_time = normalizedStart;
    } else if (!normalizeTimeStr(schedule.start_time)) {
      return res.status(400).json({ error: 'Open time (start_time) is required' });
    }

    if (end_time !== undefined) {
      const rawEnd = String(end_time).trim();
      if (rawEnd === '') {
        schedule.end_time = '';
      } else {
        const normalizedEnd = normalizeTimeStr(rawEnd);
        if (!normalizedEnd) {
          return res.status(400).json({ error: 'Invalid close time (end_time) format. Use HH:mm or leave empty.' });
        }
        schedule.end_time = normalizedEnd;
      }
    }
    if (is_schedule_enabled !== undefined) schedule.is_schedule_enabled = Boolean(is_schedule_enabled);
    if (manual_override !== undefined) schedule.manual_override = manual_override;
    if (offline_title !== undefined) schedule.offline_title = offline_title.trim();
    if (offline_message !== undefined) schedule.offline_message = offline_message.trim();
    schedule.updated_at = new Date();

    await schedule.save();
    cache.del(SCHEDULE_CACHE_KEY);

    res.json({
      success: true,
      message: 'App schedule updated successfully!',
      schedule
    });
  } catch (err) {
    console.error('Error updating schedule:', err);
    res.status(500).json({ error: 'Failed to update schedule', details: err.message });
  }
});

router.evaluateSchedule = evaluateSchedule;

module.exports = router;
