/**
 * One-time safe migration script to hash all existing plain-text passwords
 * in `profile`, `delivery_person`, and registered delivery person collections.
 *
 * Usage:
 *   node scripts/hash_existing_passwords.js
 *
 * Idempotent: skips documents whose password is already hashed (`scrypt$...`).
 */
require('dotenv').config();
const { mongoose, connectDB } = require('../db');
const Profile = require('../models/Profile');
const DeliveryPerson = require('../models/DeliveryPerson');
const {
  RegisteredDeliveryPerson,
  RegisteredDeliveryPersonSnake
} = require('../models/RegisteredDeliveryPerson');
const { hashPassword, isHashedPassword } = require('../utils/password');

async function migrateCollection(Model, label) {
  const docs = await Model.find({ password: { $exists: true, $ne: '' } })
    .select('_id password')
    .lean();

  let upgraded = 0;
  let skipped = 0;

  for (const doc of docs) {
    const raw = (doc.password ?? '').toString().trim();
    if (!raw || isHashedPassword(raw)) {
      skipped++;
      continue;
    }
    const hashed = await hashPassword(raw);
    await Model.updateOne({ _id: doc._id }, { $set: { password: hashed } });
    upgraded++;
  }

  console.log(`[${label}] upgraded=${upgraded}, already_hashed_or_empty=${skipped}`);
}

async function main() {
  await connectDB();
  await migrateCollection(Profile, 'Profile');
  await migrateCollection(DeliveryPerson, 'DeliveryPerson');
  await migrateCollection(RegisteredDeliveryPerson, 'RegisteredDeliveryPerson');
  await migrateCollection(RegisteredDeliveryPersonSnake, 'RegisteredDeliveryPersonSnake');
  console.log('Done hashing existing plain-text passwords.');
  await mongoose.disconnect();
  process.exit(0);
}

main().catch(async (err) => {
  console.error('Password migration failed:', err);
  try {
    await mongoose.disconnect();
  } catch (_) {}
  process.exit(1);
});
