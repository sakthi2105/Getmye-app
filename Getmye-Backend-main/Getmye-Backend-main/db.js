const dns = require('dns');
dns.setServers(['8.8.8.8', '8.8.4.4']);

const mongoose = require('mongoose');
require('dotenv').config();

const MONGODB_URI = process.env.MONGODB_URI || 'mongodb+srv://sivaprakash9941_db_user:KcbbWhAckjNeyjcC@cluster0.rpfdlvi.mongodb.net/getmye_org?retryWrites=true&w=majority&appName=Cluster0';

async function connectDB() {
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
