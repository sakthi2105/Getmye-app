const dns = require('dns');
dns.setServers(['8.8.8.8', '8.8.4.4']);

const mongoose = require('mongoose');
require('dotenv').config();

const MONGODB_URI = process.env.MONGODB_URI;

async function connectDB() {
  if (!MONGODB_URI) {
    console.error(' MongoDB connection error: MONGODB_URI is not set in .env');
    process.exit(1);
  }
  try {
    await mongoose.connect(MONGODB_URI, {
      maxPoolSize: 60,
      minPoolSize: 10,
      serverSelectionTimeoutMS: 5000,
      socketTimeoutMS: 45000
    });
    console.log(` MongoDB connected successfully to ${mongoose.connection.name}`);
    // Normalize any legacy mixed-case dp_status values so exact-match index queries match all online partners
    try {
      const DeliveryPerson = require('./models/DeliveryPerson');
      await DeliveryPerson.updateMany(
        { dp_status: { $regex: /[A-Z]/ } },
        [{ $set: { dp_status: { $toLower: { $trim: { input: '$dp_status' } } } } }]
      );
    } catch (normErr) {
      console.warn('dp_status normalization skipped:', normErr.message);
    }
  } catch (error) {
    console.error(' MongoDB connection error:', error.message);
    process.exit(1);
  }
}

// Connect immediately on import for compatibility with require('./db')
connectDB();

module.exports = { mongoose, connectDB };
