const express = require('express');
const router = express.Router();
const ScheduledNotification = require('../models/ScheduledNotification');
const { processDueScheduledNotifications } = require('../services/scheduledNotificationService');

// GET /api/scheduled-notifications - List scheduled notifications
router.get('/', async (req, res) => {
  try {
    const items = await ScheduledNotification.find({})
      .sort({ scheduled_at: -1, created_at: -1 })
      .limit(100)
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
