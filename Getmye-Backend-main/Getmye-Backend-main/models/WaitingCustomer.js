const mongoose = require('mongoose');

const WaitingCustomerSchema = new mongoose.Schema({
  user_id: {
    type: String,
    required: true,
    index: true
  },
  customer_name: {
    type: String,
    default: 'Customer'
  },
  customer_phone: {
    type: String,
    default: ''
  },
  reason: {
    type: String,
    default: 'no_partner_available'
  },
  order_id: {
    type: String,
    default: ''
  },
  item_name: {
    type: String,
    default: ''
  },
  quantity: {
    type: Number,
    default: 1
  },
  budget: {
    type: Number,
    default: 0
  },
  delivery_address: {
    type: String,
    default: ''
  },
  order_type: {
    type: String,
    default: 'regular'
  },
  is_welcome_offer: {
    type: Boolean,
    default: false
  },
  requested_at: {
    type: Date,
    default: Date.now
  },
  notified: {
    type: Boolean,
    default: false
  }
}, {
  collection: 'waiting_customers',
  timestamps: { createdAt: 'created_at', updatedAt: 'updated_at' }
});

WaitingCustomerSchema.index({ notified: 1, requested_at: -1 });

module.exports = mongoose.model('WaitingCustomer', WaitingCustomerSchema);

