const mongoose = require('mongoose');

const WaitingBannerSchema = new mongoose.Schema({
  banner_id: {
    type: String,
    required: true,
    unique: true,
    index: true
  },
  name: {
    type: String,
    required: true,
    default: 'Partner Kitchen'
  },
  badge: {
    type: String,
    default: 'ICONIC SPOT'
  },
  rating: {
    type: String,
    default: '4.9'
  },
  location: {
    type: String,
    default: 'Kumbakonam'
  },
  specialty: {
    type: String,
    default: 'Freshly Prepared'
  },
  prep_time: {
    type: String,
    default: '10-15m'
  },
  image_base64: {
    type: String,
    default: null
  },
  image_url: {
    type: String,
    default: null
  },
  fallback_asset: {
    type: String,
    default: 'assets/banner_biryani_crushing.jpg'
  },
  order_index: {
    type: Number,
    default: 0
  },
  is_active: {
    type: Boolean,
    default: true
  }
}, {
  collection: 'waiting_banners',
  timestamps: { createdAt: 'created_at', updatedAt: 'updated_at' }
});

module.exports = mongoose.model('WaitingBanner', WaitingBannerSchema);
