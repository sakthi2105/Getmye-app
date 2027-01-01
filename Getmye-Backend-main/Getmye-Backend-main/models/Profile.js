const mongoose = require('mongoose');

const ProfileSchema = new mongoose.Schema({
  user_id: {
    type: String,
    required: true,
    unique: true,
    index: true
  },
  mobile_number: {
    type: String,
    required: true,
    unique: true,
    index: true
  },
  password: {
    type: String,
    default: '',
    select: false
  },
  name: {
    type: String,
    default: ''
  },
  email: {
    type: String,
    default: '',
    lowercase: true,
    trim: true,
    index: true
  },
  // Stores S3 image URL string (Mixed preserves compatibility with legacy Buffer records)
  profile_picture: {
    type: mongoose.Schema.Types.Mixed,
    default: null
  },
  fixed_order_otp: {
    type: String,
    default: null
  },
  login_otp: {
    type: String,
    default: null
  },
  login_otp_created_at: {
    type: Date,
    default: null
  },
  reset_otp: {
    type: String,
    default: null
  },
  reset_otp_expires_at: {
    type: Date,
    default: null
  },
  reset_otp_sent_at: {
    type: Date,
    default: null
  },
  reset_otp_attempts: {
    type: Number,
    default: 0
  },
  fcm_token: {
    type: String,
    default: null
  },
  fcm_tokens: {
    type: [String],
    default: []
  },
  created_at: {
    type: Date,
    default: Date.now
  }
}, {
  collection: 'profile',
  timestamps: { createdAt: 'created_at', updatedAt: 'updated_at' }
});

module.exports = mongoose.model('Profile', ProfileSchema);
