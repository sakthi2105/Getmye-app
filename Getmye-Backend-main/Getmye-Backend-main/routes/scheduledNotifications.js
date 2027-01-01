const express = require('express');
const router = express.Router();
const ScheduledNotification = require('../models/ScheduledNotification');
const { processDueScheduledNotifications } = require('../services/scheduledNotificationService');

// GET /api/scheduled-notifications - List scheduled notifications
router.get('/', async (req, res) => {
  try {
    const items = await ScheduledNotification.find({})
      .sort({ scheduled_at: -1, created_at: -1 })
      .limit(200)
      .lean();
    res.json({ success: true, notifications: items });
  } catch (err) {
    res.status(500).json({ error: 'Failed to fetch scheduled notifications: ' + err.message });
  }
});

// GET /api/scheduled-notifications/pending/:user_id - Upcoming pending notifications for a customer device
router.get('/pending/:user_id', async (req, res) => {
  try {
    const userId = (req.params.user_id || '').toString().trim();
    if (!userId) {
      return res.json({ success: true, notifications: [] });
    }
    const items = await ScheduledNotification.find({
      status: 'pending',
      scheduled_at: { $gt: new Date() },
      $or: [{ target_type: 'all' }, { target_user_ids: userId }]
    })
      .sort({ scheduled_at: 1 })
      .limit(20)
      .lean();
    res.json({ success: true, notifications: items });
  } catch (err) {
    res.status(500).json({ error: 'Failed to fetch pending scheduled notifications: ' + err.message });
  }
});

// POST /api/scheduled-notifications - Create a scheduled notification
router.post('/', async (req, res) => {
  try {
    const title = (req.body.title || '').toString().trim();
    const body = (req.body.body || '').toString().trim();
    const targetType = (req.body.target_type || 'all').toString().trim().toLowerCase();
    const rawUserIds = Array.isArray(req.body.target_user_ids) ? req.body.target_user_ids : [];
    const targetUserIds = rawUserIds.map((id) => id.toString().trim()).filter(Boolean);
    const scheduledAtRaw = req.body.scheduled_at;

    if (!title) {
      return res.status(400).json({ error: 'Notification title is required' });
    }
    if (!body) {
      return res.status(400).json({ error: 'Notification body is required' });
    }
    if (targetType !== 'all' && targetType !== 'selected') {
      return res.status(400).json({ error: 'target_type must be "all" or "selected"' });
    }
    if (targetType === 'selected' && targetUserIds.length === 0) {
      return res.status(400).json({ error: 'Select at least one customer' });
    }

    const scheduledAt = scheduledAtRaw ? new Date(scheduledAtRaw) : new Date();
    if (Number.isNaN(scheduledAt.getTime())) {
      return res.status(400).json({ error: 'Invalid scheduled_at date/time' });
    }

    const scheduleId = `SCH-${Date.now()}-${Math.floor(1000 + Math.random() * 9000)}`;
    const created = await ScheduledNotification.create({
      schedule_id: scheduleId,
      title,
      body,
      target_type: targetType,
      target_user_ids: targetType === 'selected' ? targetUserIds : [],
      scheduled_at: scheduledAt,
      status: 'pending'
    });

    // If scheduled for now or in the past, trigger delivery immediately
    if (scheduledAt.getTime() <= Date.now()) {
      processDueScheduledNotifications().catch(() => {});
    }

    res.status(201).json({ success: true, notification: created });
  } catch (err) {
    res.status(500).json({ error: 'Failed to schedule notification: ' + err.message });
  }
});

// POST /api/scheduled-notifications/range - Schedule notifications across a date range and time(s)
router.post('/range', async (req, res) => {
  try {
    const title = (req.body.title || '').toString().trim();
    const body = (req.body.body || '').toString().trim();
    const targetType = (req.body.target_type || 'all').toString().trim().toLowerCase();
    const rawUserIds = Array.isArray(req.body.target_user_ids) ? req.body.target_user_ids : [];
    const targetUserIds = rawUserIds.map((id) => id.toString().trim()).filter(Boolean);

    const startDateStr = (req.body.start_date || '').toString().trim();
    const endDateStr = (req.body.end_date || '').toString().trim();
    const rawTimes = Array.isArray(req.body.times) ? req.body.times : [];
    const tzOffsetMinutes = Number.isFinite(Number(req.body.timezone_offset_minutes))
      ? Number(req.body.timezone_offset_minutes)
      : 330; // Default IST (+05:30)

    if (!title) {
      return res.status(400).json({ error: 'Notification title is required' });
    }
    if (!body) {
      return res.status(400).json({ error: 'Notification body is required' });
    }
    if (targetType !== 'all' && targetType !== 'selected') {
      return res.status(400).json({ error: 'target_type must be "all" or "selected"' });
    }
    if (targetType === 'selected' && targetUserIds.length === 0) {
      return res.status(400).json({ error: 'Select at least one customer' });
    }

    const datePattern = /^(\d{4})-(\d{2})-(\d{2})$/;
    const startMatch = startDateStr.match(datePattern);
    const endMatch = endDateStr.match(datePattern);
    if (!startMatch || !endMatch) {
      return res.status(400).json({ error: 'Valid start_date and end_date (YYYY-MM-DD) are required' });
    }

    const startUtcDay = Date.UTC(Number(startMatch[1]), Number(startMatch[2]) - 1, Number(startMatch[3]));
    const endUtcDay = Date.UTC(Number(endMatch[1]), Number(endMatch[2]) - 1, Number(endMatch[3]));
    if (endUtcDay < startUtcDay) {
      return res.status(400).json({ error: 'end_date must be on or after start_date' });
    }

    const totalDays = Math.floor((endUtcDay - startUtcDay) / (24 * 60 * 60 * 1000)) + 1;
    if (totalDays > 365) {
      return res.status(400).json({ error: 'Date range cannot exceed 365 days' });
    }

    const timePattern = /^([01]?\d|2[0-3]):([0-5]\d)$/;
    const uniqueTimes = [];
    const seenTimes = new Set();
    for (const t of rawTimes) {
      const tStr = (t || '').toString().trim();
      const m = tStr.match(timePattern);
      if (!m) {
        return res.status(400).json({ error: `Invalid time format "${tStr}". Use HH:mm (24-hour)` });
      }
      const normalized = `${m[1].padStart(2, '0')}:${m[2]}`;
      if (!seenTimes.has(normalized)) {
        seenTimes.add(normalized);
        uniqueTimes.push({ hour: Number(m[1]), minute: Number(m[2]), label: normalized });
      }
    }

    if (uniqueTimes.length === 0) {
      return res.status(400).json({ error: 'At least one schedule time is required' });
    }
    if (totalDays * uniqueTimes.length > 500) {
      return res.status(400).json({ error: 'Too many notifications in one batch (max 500)' });
    }

    const nowMs = Date.now();
    const graceMs = 60 * 1000; // Allow slots up to 1 minute in the past
    const batchId = `BATCH-${Date.now()}-${Math.floor(1000 + Math.random() * 9000)}`;
    const docsToCreate = [];
    let skippedPastCount = 0;

    for (let dayIdx = 0; dayIdx < totalDays; dayIdx++) {
      const dayBaseUtc = startUtcDay + dayIdx * 24 * 60 * 60 * 1000;
      const d = new Date(dayBaseUtc);
      const y = d.getUTCFullYear();
      const m = d.getUTCMonth();
      const day = d.getUTCDate();

      for (const t of uniqueTimes) {
        const scheduledUtcMs = Date.UTC(y, m, day, t.hour, t.minute) - tzOffsetMinutes * 60 * 1000;
        if (scheduledUtcMs < nowMs - graceMs) {
          skippedPastCount++;
          continue;
        }
        const idx = docsToCreate.length;
        const scheduleId = `SCH-${Date.now()}-${idx}-${Math.floor(1000 + Math.random() * 9000)}`;
        docsToCreate.push({
          schedule_id: scheduleId,
          title,
          body,
          target_type: targetType,
          target_user_ids: targetType === 'selected' ? targetUserIds : [],
          scheduled_at: new Date(scheduledUtcMs),
          status: 'pending',
          batch_id: batchId,
          range_start_date: startDateStr,
          range_end_date: endDateStr
        });
      }
    }

    if (docsToCreate.length === 0) {
      return res.status(400).json({
        error: 'All scheduled dates/times in this range are already in the past'
      });
    }

    const created = await ScheduledNotification.insertMany(docsToCreate);
    res.status(201).json({
      success: true,
      batch_id: batchId,
      created_count: created.length,
      skipped_past_count: skippedPastCount,
      notifications: created
    });
  } catch (err) {
    res.status(500).json({ error: 'Failed to schedule range notifications: ' + err.message });
  }
});

// DELETE /api/scheduled-notifications/batch/:batch_id - Delete all pending/scheduled notifications in a batch
router.delete('/batch/:batch_id', async (req, res) => {
  try {
    const batchId = (req.params.batch_id || '').toString().trim();
    if (!batchId) {
      return res.status(400).json({ error: 'batch_id is required' });
    }
    const result = await ScheduledNotification.deleteMany({ batch_id: batchId });
    if (result.deletedCount === 0) {
      return res.status(404).json({ error: 'No scheduled notifications found for this batch' });
    }
    res.json({ success: true, deleted_count: result.deletedCount });
  } catch (err) {
    res.status(500).json({ error: 'Failed to delete batch notifications: ' + err.message });
  }
});

// DELETE /api/scheduled-notifications/:id - Cancel/delete scheduled notification
router.delete('/:id', async (req, res) => {
  try {
    const id = (req.params.id || '').toString().trim();
    if (!id) {
      return res.status(400).json({ error: 'Notification id is required' });
    }

    const deleted = await ScheduledNotification.findOneAndDelete({
      $or: [{ schedule_id: id }, ...(id.match(/^[0-9a-fA-F]{24}$/) ? [{ _id: id }] : [])]
    });

    if (!deleted) {
      return res.status(404).json({ error: 'Scheduled notification not found' });
    }

    res.json({ success: true, message: 'Scheduled notification removed' });
  } catch (err) {
    res.status(500).json({ error: 'Failed to delete scheduled notification: ' + err.message });
  }
});

module.exports = router;
