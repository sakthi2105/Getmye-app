const mongoose = require('mongoose');

const OrderSchema = new mongoose.Schema({
  order_id: {
    type: String,
    required: true,
    unique: true,
    index: true
  },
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
  customer_latitude: {
    type: Number,
    default: null
  },
  customer_longitude: {
    type: Number,
    default: null
  },
  delivery_address: {
    type: String,
    required: true
  },
  item_name: {
    type: String,
    required: true
  },
  budget: {
    type: Number,
    default: 0
  },
  quantity: {
    type: Number,
    default: 1
  },
  is_welcome_offer: {
    type: Boolean,
    default: false,
    index: true
  },
  is_test_order: {
    type: Boolean,
    default: false,
    index: true
  },
  order_type: {
    type: String,
    enum: ['regular', 'welcome_offer', 'custom'],
    default: 'regular'
  },
  partner_id: {
    type: String,
    default: null,
    index: true
  },
  partner_name: {
    type: String,
    default: null
  },
  partner_phone: {
    type: String,
    default: null
  },
  partner_profile_picture: {
    type: String,
    default: null
  },
  status: {
    type: String,
    enum: [
      'pending',
      'accepted',
      'queued_accepted',
      'purchasing_food',
      'bill_sent',
      'picked_up',
      'in_transit',
      'delivered',
      'cancelled',
      'declined',
      'rejected'
    ],
    default: 'pending',
    index: true
  },
  decline_reason: {
    type: String,
    default: null
  },
  declined_by: {
    type: String,
    default: null
  },
  current_assigned_partner_id: {
    type: String,
    default: null,
    index: true
  },
  assignment_expires_at: {
    type: Date,
    default: null,
    index: true
  },
  assignment_timeout_seconds: {
    type: Number,
    default: 60
  },
  declined_partners: {
    type: [String],
    default: []
  },
  timed_out_partners: {
    type: [String],
    default: []
  },
  assignment_history: [
    {
      partner_id: { type: String },
      partner_name: { type: String, default: '' },
      distance_km: { type: Number, default: 0 },
      offered_at: { type: Date, default: Date.now },
      responded_at: { type: Date, default: null },
      status: {
        type: String,
        enum: ['offered', 'accepted', 'declined', 'timeout'],
        default: 'offered'
      },
      decline_reason: { type: String, default: null }
    }
  ],
  delivery_fee: {
    type: Number,
    default: 0
  },
  item_total: {
    type: Number,
    default: 0
  },
  tip_amount: {
    type: Number,
    default: 0
  },
  grand_total: {
    type: Number,
    default: 0
  },
  bill_image_url: {
    type: String,
    default: null
  },
  bill_images: {
    type: [String],
    default: []
  },
  cod_otp: {
    type: String,
    default: '1234'
  },
  payment_method: {
    type: String,
    default: 'Cash on Delivery (COD)'
  },
  payment_status: {
    type: String,
    enum: ['pending', 'paid', 'success', 'failed'],
    default: 'pending'
  },
  cancel_reason: {
    type: String,
    default: null
  },
  cancelled_by: {
    type: String,
    default: null
  },
  cancelled_at: {
    type: Date,
    default: null
  },
  accepted_at: {
    type: Date,
    default: null
  },
  item_added_at: {
    type: Date,
    default: null
  },
  bill_sent_at: {
    type: Date,
    default: null
  },
  price_range: {
    type: String,
    default: null
  },
  price_range_status: {
    type: String,
    enum: ['none', 'pending', 'accepted', 'rejected'],
    default: 'none'
  },
  price_range_sent_at: {
    type: Date,
    default: null
  },
  price_range_accepted_at: {
    type: Date,
    default: null
  },
  picked_up_at: {
    type: Date,
    default: null
  },
  delivered_at: {
    type: Date,
    default: null
  },

  // Delivery Fee — locked at the moment customer clicks Proceed to Pay
  // Calculated from partner's GPS at hotel → customer delivery location
  delivery_fee_distance_km: {
    type: Number,
    default: null
  },
  delivery_fee_locked_at: {
    type: Date,
    default: null
  },
  partner_hotel_latitude: {
    type: Number,
    default: null
  },
  partner_hotel_longitude: {
    type: Number,
    default: null
  },
  arrived_at_customer_at: {
    type: Date,
    default: null
  },
  messages: [
    {
      sender: { type: String, enum: ['customer', 'partner'], required: true },
      sender_name: { type: String, default: '' },
      text: { type: String, required: true },
      time: { type: String, default: '' },
      timestamp: { type: Date, default: Date.now }
    }
  ],
  items: [
    {
      name: { type: String, required: true },
      hotel_name: { type: String, default: '' },
      quantity: { type: Number, default: 1 },
      price: { type: Number, default: 0 },
      is_collected: { type: Boolean, default: false }
    }
  ],
  bill_confirmed: {
    type: Boolean,
    default: false
  },
  queued_behind_order_id: {
    type: String,
    default: null,
    index: true
  },
  is_batch_order: {
    type: Boolean,
    default: false
  },
  offer_stock_decremented: {
    type: Boolean,
    default: false
  },
  client_request_id: {
    type: String,
    default: undefined
  }
}, {
  collection: 'orders',
  timestamps: { createdAt: 'created_at', updatedAt: 'updated_at' }
});

OrderSchema.index({ partner_id: 1, created_at: -1 });
OrderSchema.index({ partner_id: 1, delivered_at: -1 });
OrderSchema.index({ partner_id: 1, cancelled_at: -1 });
OrderSchema.index({ partner_id: 1, updated_at: -1 });
OrderSchema.index({ partner_id: 1, status: 1 });
OrderSchema.index({ user_id: 1, created_at: -1 });
OrderSchema.index({ status: 1, current_assigned_partner_id: 1 });
OrderSchema.index({ status: 1, assignment_expires_at: 1 });
OrderSchema.index({ status: 1, created_at: -1 });
OrderSchema.index({ status: 1, cancelled_at: -1 });
OrderSchema.index({ created_at: -1 });
OrderSchema.index({ client_request_id: 1 }, { unique: true, sparse: true });

module.exports = mongoose.model('Order', OrderSchema);
