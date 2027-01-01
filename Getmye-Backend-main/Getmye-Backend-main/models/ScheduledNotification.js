const mongoose = require('mongoose');

const ScheduledNotificationSchema = new mongoose.Schema({
  schedule_id: {
    type: String,
    required: true,
    unique: true,
    index: true
  },
  title: {
    type: String,
    required: true,
    trim: true
  },
  body: {
    type: String,
    required: true,
    trim: true
  },
  target_type: {
    type: String,
    enum: ['all', 'selected'],
    default: 'all',
    required: true
  },
  target_user_ids: {
    type: [String],
    default: []
  },
  scheduled_at: {
    type: Date,
    required: true,
    index: true
  },
  status: {
    type: String,
    enum: ['pending', 'processing', 'sent', 'cancelled', 'failed'],
    default: 'pending',
    index: true
  },
  sent_at: {
    type: Date,
    default: null
  },
  sent_count: {
    type: Number,
    default: 0
  },
  error_message: {
    type: String,
    default: null
  },
  batch_id: {
    type: String,
    default: null,
    index: true
  },
  range_start_date: {
    type: String,
    default: null
  },
  range_end_date: {
    type: String,
    default: null
  }
}, {
  collection: 'scheduled_notifications',
  timestamps: { createdAt: 'created_at', updatedAt: 'updated_at' }
});

ScheduledNotificationSchema.index({ status: 1, scheduled_at: 1 });

module.exports = mongoose.model('ScheduledNotification', ScheduledNotificationSchema);
