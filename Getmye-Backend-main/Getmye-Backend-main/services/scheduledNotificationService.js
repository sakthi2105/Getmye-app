const ScheduledNotification = require('../models/ScheduledNotification');
const Notification = require('../models/Notification');
const Profile = require('../models/Profile');
const { emitCustomerAdminNotification } = require('./socketService');

let isRunning = false;

/**
 * Checks for pending scheduled notifications whose scheduled_at <= now
 * and delivers them to target customers (DB + Socket.IO).
 */
async function processDueScheduledNotifications() {
  if (isRunning) return;
  isRunning = true;

  try {
    const now = new Date();
    const dueJobs = await ScheduledNotification.find({
      status: 'pending',
      scheduled_at: { $lte: now }
    })
      .sort({ scheduled_at: 1 })
      .limit(10)
      .lean();

    for (const rawJob of dueJobs) {
      const job = await ScheduledNotification.findOneAndUpdate(
        { _id: rawJob._id, status: 'pending' },
        { $set: { status: 'processing' } },
        { new: true }
      );
      if (!job) continue;

      try {
        let recipients = [];
        if (job.target_type === 'all') {
          recipients = await Profile.find({}, 'user_id mobile_number').lean();
        } else {
          const ids = Array.isArray(job.target_user_ids) ? job.target_user_ids.filter(Boolean) : [];
          if (ids.length > 0) {
            recipients = await Profile.find({ user_id: { $in: ids } }, 'user_id mobile_number').lean();
          }
        }

        const uniqueRecipients = new Map();
        for (const r of recipients) {
          const uid = (r.user_id || '').toString().trim();
          if (!uid) continue;
          if (!uniqueRecipients.has(uid)) {
            uniqueRecipients.set(uid, {
              user_id: uid,
              mobile_number: (r.mobile_number || '').toString().trim()
            });
          }
        }

        const recipientList = Array.from(uniqueRecipients.values());
        const nowTs = Date.now();
        const docs = recipientList.map((r, idx) => ({
          notification_id: `NOTIF-${job.schedule_id}-${nowTs}-${idx}`,
          recipient_id: r.user_id,
          recipient_type: 'customer',
          type: 'admin_scheduled',
          title: job.title,
          message: job.body,
          is_read: false
        }));

        if (docs.length > 0) {
          await Notification.insertMany(docs, { ordered: false });
          for (let i = 0; i < recipientList.length; i++) {
            const r = recipientList[i];
            emitCustomerAdminNotification(r.user_id, r.mobile_number, {
              notification_id: docs[i].notification_id,
              type: 'admin_scheduled',
              title: job.title,
              message: job.body,
              created_at: new Date().toISOString()
            });
          }
        }

        job.status = 'sent';
        job.sent_at = new Date();
        job.sent_count = docs.length;
        job.error_message = null;
        await job.save();
        console.log(`📣 Scheduled notification ${job.schedule_id} sent to ${docs.length} customer(s).`);
      } catch (jobErr) {
        job.status = 'failed';
        job.error_message = jobErr.message || 'Failed to send';
        await job.save();
        console.error(`❌ Scheduled notification ${job.schedule_id} failed:`, jobErr.message);
      }
    }
  } catch (err) {
    console.error('Scheduled notification ticker error:', err.message);
  } finally {
    isRunning = false;
  }
}

module.exports = {
  processDueScheduledNotifications
};
