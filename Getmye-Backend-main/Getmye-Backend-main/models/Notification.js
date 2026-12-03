const mongoose = require('mongoose');

const NotificationSchema = new mongoose.Schema({
  notification_id: {
    type: String,
    required: true,
    unique: true
  },
  recipient_id: {
    type: String,
    required: true,
    index: true
  },
  recipient_type: {
    type: String,
    enum: ['customer', 'partner'],
    required: true
  },
  order_id: {
    type: String,
    default: null
  },
  order_snapshot: {
    type: mongoose.Schema.Types.Mixed,
    default: null
  },
  type: {
    type: String,
    default: 'general',
    index: true
  },
  title: {
    type: String,
    required: true
  },
  message: {
    type: String,
    required: true
  },
  is_read: {
    type: Boolean,
    default: false
  }
}, {
  collection: 'notifications',
  timestamps: { createdAt: 'created_at', updatedAt: 'updated_at' }
});

NotificationSchema.index({ recipient_id: 1, recipient_type: 1, is_read: 1, created_at: -1 });

module.exports = mongoose.model('Notification', NotificationSchema);
