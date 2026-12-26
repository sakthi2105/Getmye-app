const mongoose = require('mongoose');

const appVersionSchema = new mongoose.Schema({
  config_id: {
    type: String,
    required: true,
    unique: true,
    default: 'DEFAULT_APP_VERSION'
  },
  min_version: {
    type: String,
    default: '1.0.10',
    trim: true
  },
  latest_version: {
    type: String,
    default: '1.0.10',
    trim: true
  },
  min_build_number: {
    type: Number,
    default: 12
  },
  latest_build_number: {
    type: Number,
    default: 12
  },
  force_update: {
    type: Boolean,
    default: true
  },
  play_store_url: {
    type: String,
    default: 'https://play.google.com/store/apps/details?id=com.getmye.app',
    trim: true
  },
  title: {
    type: String,
    default: 'Update Available',
    trim: true
  },
  message: {
    type: String,
    default: 'A new version of Getmye is available on Google Play. Please update now to continue using the app.',
    trim: true
  },
  updated_at: {
    type: Date,
    default: Date.now
  }
});

module.exports = mongoose.model('AppVersion', appVersionSchema);
