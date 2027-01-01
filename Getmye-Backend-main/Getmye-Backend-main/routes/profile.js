const express = require('express');
const router = express.Router();
const Profile = require('../models/Profile');
const DeliveryPerson = require('../models/DeliveryPerson');
const { getNextSequence } = require('../models/Counter');
const { resolveStoredImageValue } = require('../utils/s3Storage');

const dns = require('dns');
if (dns.setDefaultResultOrder) {
  dns.setDefaultResultOrder('ipv4first');
}

const crypto = require('crypto');
const nodemailer = require('nodemailer');
const { createRateLimiter } = require('../utils/rateLimit');
const { hashPassword, verifyPassword } = require('../utils/password');

const OTP_EXPIRY_MS = 10 * 60 * 1000;
const OTP_RESEND_COOLDOWN_MS = 60 * 1000;
const MAX_RESET_OTP_ATTEMPTS = 5;

const sendOtpRateLimiter = createRateLimiter({
  windowMs: 15 * 60 * 1000,
  maxRequests: 10,
  message: 'Too many OTP requests from this IP. Please try again after 15 minutes.'
});

const verifyOtpRateLimiter = createRateLimiter({
  windowMs: 15 * 60 * 1000,
  maxRequests: 15,
  message: 'Too many verification attempts. Please try again after 15 minutes.'
});

const emailUser = process.env.EMAIL_USER || 'getmye.official@gmail.com';
const emailPass = process.env.EMAIL_PASS || 'wyabgjacrprbdtgu';

function createSmtpTransporter({ port = 465, secure = true, pool = false } = {}) {
  if (!emailUser || !emailPass) return null;
  return nodemailer.createTransport({
    host: 'smtp.gmail.com',
    port,
    secure,
    family: 4,
    pool,
    ...(pool ? { maxConnections: 3, maxMessages: 100 } : {}),
    auth: { user: emailUser, pass: emailPass },
    tls: { rejectUnauthorized: false },
    connectionTimeout: 10000,
    greetingTimeout: 10000,
    socketTimeout: 15000
  });
}

// Reuse a single pooled SSL transporter for primary email dispatch
const primaryMailTransporter = createSmtpTransporter({ port: 465, secure: true, pool: true });

// Fast email sending helper with STARTTLS (port 587) fallback
async function sendEmailOtp(email, otp) {
  if (!primaryMailTransporter) {
    console.log(`🔑 [EMAIL OTP GATEWAY] Target email: ${email} -> OTP: ${otp} (Set EMAIL_USER and EMAIL_PASS in .env for live SMTP delivery)`);
    return false;
  }

  const mailOptions = {
    from: `"Getmye" <${emailUser}>`,
    to: email,
    replyTo: emailUser,
    subject: `${otp} is your Getmye verification code`,
    text: `Your Getmye password verification code is: ${otp}\n\nThis code is valid for 10 minutes. If you did not request this, please ignore this email.\n\nGetmye Security Team`,
    html: `
      <div style="font-family: Arial, Helvetica, sans-serif; max-width: 480px; margin: 0 auto; padding: 24px; background: #ffffff; border: 1px solid #e0e0e0; border-radius: 8px;">
        <h2 style="color: #0f172a; margin-top: 0;">Getmye Verification</h2>
        <p style="color: #475569; font-size: 15px; line-height: 1.5;">Here is your password reset verification code:</p>
        <div style="text-align: center; margin: 24px 0;">
          <span style="display: inline-block; font-size: 32px; font-weight: bold; letter-spacing: 6px; color: #059669; background: #f0fdf4; padding: 12px 24px; border-radius: 6px; border: 1px solid #bbf7d0;">
            ${otp}
          </span>
        </div>
        <p style="color: #64748b; font-size: 13px;">This code will expire in 10 minutes. Do not share this code with anyone.</p>
        <hr style="border: none; border-top: 1px solid #eee; margin: 20px 0;" />
        <p style="color: #94a3b8; font-size: 11px; margin-bottom: 0;">If you didn't request this code, you can safely ignore this email.</p>
      </div>
    `
  };

  try {
    const info = await primaryMailTransporter.sendMail(mailOptions);
    console.log(`✅ [EMAIL OTP SENT] Fast dispatch to ${email} (Message ID: ${info.messageId})`);
    return true;
  } catch (err) {
    console.warn(`⚠️ [EMAIL OTP RETRY] Primary port 465 failed (${err.message}). Retrying via STARTTLS port 587...`);
    const fallbackTransporter = createSmtpTransporter({ port: 587, secure: false, pool: false });
    try {
      const info = await fallbackTransporter.sendMail(mailOptions);
      console.log(`✅ [EMAIL OTP SENT] Fallback port 587 dispatch to ${email} (Message ID: ${info.messageId})`);
      return true;
    } catch (fallbackErr) {
      console.error(`⚠️ [EMAIL OTP ERROR] Nodemailer error:`, fallbackErr.message);
      return false;
    } finally {
      fallbackTransporter?.close();
    }
  }
}

function toBase64(val) {
  if (!val) return '';
  if (Buffer.isBuffer(val)) return val.toString('base64');
  if (val.buffer && Buffer.isBuffer(val.buffer)) return val.buffer.toString('base64');
  if (typeof val.toString === 'function') {
    const res = val.toString('base64');
    if (res && res !== '[object Object]') return res;
  }
  return Buffer.from(val).toString('base64');
}

function generateOTP() {
  return crypto.randomInt(100000, 1000000).toString();
}

// ✅ Dispatch SMS via Twilio to the physical phone owning the mobile number
async function sendSmsOtp(mobileNumber, otp) {
  const accountSid = process.env.TWILIO_ACCOUNT_SID;
  const authToken = process.env.TWILIO_AUTH_TOKEN;
  const fromNumber = process.env.TWILIO_PHONE_NUMBER;

  if (accountSid && authToken && fromNumber) {
    try {
      const client = require('twilio')(accountSid, authToken);
      const formattedTo = mobileNumber.startsWith('+') ? mobileNumber : `+91${mobileNumber}`;
      await client.messages.create({
        body: `Your GETMYE verification OTP is: ${otp}. Do not share this OTP with anyone.`,
        from: fromNumber,
        to: formattedTo
      });
      console.log(`✅ Twilio SMS sent to ${formattedTo}: OTP ${otp}`);
      return true;
    } catch (smsErr) {
      console.error('❌ Twilio SMS error:', smsErr.message);
    }
  } else {
    console.log(`ℹ️ [SMS Gateway] Target device +91${mobileNumber} OTP: ${otp}`);
  }
  return false;
}

// Diagnostic endpoint to check SMTP connectivity on Render
router.get('/test-smtp', async (req, res) => {
  const net = require('net');
  const results = {
    dns4: null,
    port465_tcp: null,
    port587_tcp: null,
    nodemailer_465: null,
    nodemailer_587: null,
  };

  try {
    results.dns4 = await dns.promises.resolve4('smtp.gmail.com');
  } catch (e) {
    results.dns4 = 'Error: ' + e.message;
  }

  // Test raw TCP connect to 465
  results.port465_tcp = await new Promise(resolve => {
    const s = net.connect({ host: (results.dns4?.[0] || 'smtp.gmail.com'), port: 465, timeout: 5000 }, () => {
      s.destroy();
      resolve('CONNECTED');
    });
    s.on('error', e => resolve('ERROR: ' + e.message));
    s.on('timeout', () => { s.destroy(); resolve('TIMEOUT'); });
  });

  // Test raw TCP connect to 587
  results.port587_tcp = await new Promise(resolve => {
    const s = net.connect({ host: (results.dns4?.[0] || 'smtp.gmail.com'), port: 587, timeout: 5000 }, () => {
      s.destroy();
      resolve('CONNECTED');
    });
    s.on('error', e => resolve('ERROR: ' + e.message));
    s.on('timeout', () => { s.destroy(); resolve('TIMEOUT'); });
  });

  // Test nodemailer on port 465
  try {
    const t465 = nodemailer.createTransport({
      host: (results.dns4?.[0] || 'smtp.gmail.com'),
      port: 465,
      secure: true,
      auth: { user: emailUser, pass: emailPass },
      tls: { servername: 'smtp.gmail.com', rejectUnauthorized: false },
      connectionTimeout: 5000
    });
    await t465.verify();
    results.nodemailer_465 = 'VERIFIED_SUCCESS';
  } catch (e) {
    results.nodemailer_465 = 'ERROR: ' + e.message;
  }

  // Test nodemailer on port 587
  try {
    const t587 = nodemailer.createTransport({
      host: (results.dns4?.[0] || 'smtp.gmail.com'),
      port: 587,
      secure: false,
      auth: { user: emailUser, pass: emailPass },
      tls: { servername: 'smtp.gmail.com', rejectUnauthorized: false },
      connectionTimeout: 5000
    });
    await t587.verify();
    results.nodemailer_587 = 'VERIFIED_SUCCESS';
  } catch (e) {
    results.nodemailer_587 = 'ERROR: ' + e.message;
  }

  res.json(results);
});

// ✅ POST /api/profile — login or create user & send OTP to target mobile number
router.post('/', async (req, res) => {
  console.log('POST /api/profile body:', req.body);
  const { mobile_number } = req.body;

  if (!mobile_number) {
    return res.status(400).json({ message: 'Mobile number is required' });
  }

  try {
    let user = await Profile.findOne({ mobile_number });

    if (!user) {
      const userId = await getNextSequence('user_id', 'usr_', 3);

      try {
        user = await Profile.create({
          user_id: userId,
          mobile_number
        });
      } catch (err) {
        if (err.code === 11000) {
          user = await Profile.findOne({ mobile_number });
        } else {
          throw err;
        }
      }
    }

    const otp = generateOTP();
    user.login_otp = otp;
    user.login_otp_created_at = new Date();
    await user.save();
    console.log(`Generated OTP for ${mobile_number}: ${otp}`);

    // Dispatch SMS to the physical mobile holding that SIM
    await sendSmsOtp(mobile_number, otp);

    res.json({ message: 'OTP sent successfully', otp, user_id: user.user_id });
  } catch (err) {
    console.error('POST /api/profile error:', err);
    res.status(500).json({ message: 'Server error', error: err.message });
  }
});

// ✅ GET /api/profile/otp/:mobile_number — target device fetches its incoming OTP
router.get('/otp/:mobile_number', async (req, res) => {
  const { mobile_number } = req.params;
  try {
    const user = await Profile.findOne({ mobile_number });
    if (!user || !user.login_otp) {
      return res.status(404).json({ error: 'No active OTP found for this mobile number' });
    }
    res.json({
      success: true,
      mobile_number: user.mobile_number,
      otp: user.login_otp,
      created_at: user.login_otp_created_at
    });
  } catch (err) {
    console.error('Fetch OTP error:', err);
    res.status(500).json({ error: 'Failed to fetch OTP' });
  }
});

// ✅ POST /api/profile/verify-otp — verify login OTP on server
router.post('/verify-otp', async (req, res) => {
  const { mobile_number, otp } = req.body;
  if (!mobile_number || !otp) {
    return res.status(400).json({ error: 'mobile_number and otp are required' });
  }
  try {
    const user = await Profile.findOne({ mobile_number });
    if (!user) return res.status(404).json({ error: 'User not found' });
    if (user.login_otp === otp.toString().trim()) {
      res.json({ success: true, message: 'OTP verified successfully', user_id: user.user_id });
    } else {
      res.status(400).json({ error: 'Invalid OTP entered' });
    }
  } catch (err) {
    console.error('Verify OTP error:', err);
    res.status(500).json({ error: 'Failed to verify OTP' });
  }
});

// ✅ GET /api/profile/admin/all - List all customers for Admin portal
router.get('/admin/all', async (req, res) => {
  try {
    const Order = require('../models/Order');
    const users = await Profile.find({})
      .select('user_id name email mobile_number profile_picture created_at updated_at')
      .sort({ created_at: -1 })
      .lean();

    const orderCounts = await Order.aggregate([
      { $match: { user_id: { $ne: null } } },
      { $group: { _id: '$user_id', count: { $sum: 1 } } }
    ]);
    const countMap = new Map(orderCounts.map(o => [String(o._id), o.count]));

    const customers = users.map(u => ({
      user_id: u.user_id,
      name: u.name || '',
      email: u.email || '',
      mobile_number: u.mobile_number || '',
      profile_picture_url: resolveStoredImageValue(u.profile_picture) || null,
      orders_count: countMap.get(String(u.user_id)) || 0,
      created_at: u.created_at || null,
      updated_at: u.updated_at || null
    }));

    res.json({ success: true, count: customers.length, customers });
  } catch (err) {
    console.error('❌ Error fetching admin customers list:', err);
    res.status(500).json({ error: 'Failed to fetch customers: ' + err.message });
  }
});

// ✅ DELETE /api/profile/admin/:user_id - Permanently delete customer and their details from DB
router.delete('/admin/:user_id', async (req, res) => {
  try {
    const rawId = (req.params.user_id || '').toString().trim();
    if (!rawId) {
      return res.status(400).json({ error: 'user_id is required' });
    }

    const user = await Profile.findOne({
      $or: [{ user_id: rawId }, { mobile_number: rawId }]
    });
    if (!user) {
      return res.status(404).json({ error: 'Customer not found' });
    }

    const Address = require('../models/Address');
    const Notification = require('../models/Notification');
    const WaitingCustomer = require('../models/WaitingCustomer');

    await Promise.all([
      Profile.deleteOne({ _id: user._id }),
      Address.deleteMany({ user_id: user.user_id }),
      Notification.deleteMany({ recipient_id: user.user_id, recipient_type: 'customer' }),
      WaitingCustomer.deleteMany({ user_id: user.user_id })
    ]);

    console.log(`🗑️ Admin deleted customer ${user.user_id} (${user.mobile_number}) and related details`);
    res.json({
      success: true,
      message: 'Customer deleted successfully',
      user_id: user.user_id
    });
  } catch (err) {
    console.error('❌ Error deleting customer from admin:', err);
    res.status(500).json({ error: 'Failed to delete customer: ' + err.message });
  }
});

// ✅ GET /api/profile/:mobile_number
router.get('/:mobile_number', async (req, res) => {
  const { mobile_number } = req.params;

  try {
    const user = await Profile.findOne({ mobile_number }).lean();

    if (user) {
      const resolvedPic = resolveStoredImageValue(user.profile_picture, { rawBase64Fallback: true }) || '';
      res.json({
        user_id: user.user_id,
        name: user.name ?? '',
        email: user.email ?? '',
        mobile_number: user.mobile_number ?? '',
        profile_picture: resolvedPic,
        profile_picture_url: resolveStoredImageValue(user.profile_picture)
      });
    } else {
      res.status(404).json({ message: 'User not found' });
    }
  } catch (err) {
    console.error('❌ Fetch profile error:', err);
    res.status(500).json({ message: 'Server error', error: err.message });
  }
});

// ✅ POST /api/profile/fetch
router.post('/fetch', async (req, res) => {
  const { user_id } = req.body;

  if (!user_id) {
    return res.status(400).json({ message: 'user_id is required' });
  }

  try {
    const user = await Profile.findOne({ user_id }).lean();

    if (!user) {
      return res.status(404).json({ message: 'User not found' });
    }

    const profilePictureUrl = resolveStoredImageValue(user.profile_picture);

    res.json({
      name: user.name,
      mobile_number: user.mobile_number,
      profile_picture_url: profilePictureUrl
    });
  } catch (err) {
    console.error('Error fetching profile:', err);
    res.status(500).json({ message: 'Server error' });
  }
});

// ✅ POST /api/profile/register — Customer new account creation (Mobile + Password + Email)
router.post('/register', async (req, res) => {
  try {
    const { mobile_number, password, name, email } = req.body;
    if (!mobile_number || !password) {
      return res.status(400).json({ error: 'Mobile number and password are required' });
    }
    const cleanMobile = mobile_number.toString().trim();
    if (!/^[0-9]{10}$/.test(cleanMobile)) {
      return res.status(400).json({ error: 'Please enter a valid 10-digit mobile number' });
    }
    const cleanEmail = (email || '').toString().trim().toLowerCase();
    if (!cleanEmail || !cleanEmail.includes('@') || !cleanEmail.includes('.')) {
      return res.status(400).json({ error: 'A valid Email ID is mandatory to create an account' });
    }
    const existing = await Profile.findOne({ mobile_number: cleanMobile });
    if (existing) {
      return res.status(400).json({ error: 'This mobile number is already registered. Please login.' });
    }
    const existingEmail = await Profile.findOne({ email: cleanEmail });
    if (existingEmail) {
      return res.status(400).json({ error: 'This email ID is already registered with another account. Please use a different email.' });
    }
    const userId = await getNextSequence('user_id', 'usr_', 3);
    const hashedPassword = await hashPassword(password);
    const user = await Profile.create({
      user_id: userId,
      mobile_number: cleanMobile,
      password: hashedPassword,
      name: (name || '').trim(),
      email: cleanEmail
    });
    res.json({
      success: true,
      message: 'Account created successfully',
      user_id: user.user_id,
      mobile_number: user.mobile_number,
      name: user.name,
      email: user.email
    });
  } catch (err) {
    console.error('Customer register error:', err);
    res.status(500).json({ error: 'Failed to create account: ' + err.message });
  }
});

// ✅ POST /api/profile/login — Customer login with Mobile + Password (NO OTP)
router.post('/login', async (req, res) => {
  try {
    const { mobile_number, password } = req.body;
    if (!mobile_number || !password) {
      return res.status(400).json({ error: 'Mobile number and password are required' });
    }
    const cleanMobile = mobile_number.toString().trim();
    const user = await Profile.findOne({ mobile_number: cleanMobile }).select('+password');
    if (!user) {
      return res.status(404).json({ error: 'Account not found. Please create a new account.' });
    }
    const cleanInputPassword = password.toString().trim();
    if (user.password) {
      const { match, needsRehash } = await verifyPassword(cleanInputPassword, user.password);
      if (!match) {
        return res.status(401).json({ error: 'Incorrect password. Please try again.' });
      }
      // Transparently upgrade legacy plain-text password to salted scrypt hash on login
      if (needsRehash) {
        user.password = await hashPassword(cleanInputPassword);
        await user.save();
      }
    } else {
      // First time password setup for existing users (stored securely as salted scrypt hash)
      user.password = await hashPassword(cleanInputPassword);
      await user.save();
    }
    const resolvedPic = resolveStoredImageValue(user.profile_picture, { rawBase64Fallback: true });
    res.json({
      success: true,
      message: 'Login successful',
      user_id: user.user_id,
      mobile_number: user.mobile_number,
      name: user.name || '',
      email: user.email || '',
      profile_picture: resolvedPic || null,
      profile_picture_url: resolveStoredImageValue(user.profile_picture) || null
    });
  } catch (err) {
    console.error('Customer login error:', err);
    res.status(500).json({ error: 'Failed to login: ' + err.message });
  }
});

function maskEmail(email) {
  if (!email || !email.includes('@')) return email || '';
  const [name, domain] = email.split('@');
  if (name.length <= 2) return `${name[0]}*@${domain}`;
  const start = name.slice(0, 2);
  const end = name.slice(-1);
  return `${start}****${end}@${domain}`;
}

function extractLookupQuery({ mobile_number, email, identifier }) {
  const rawMobile = (mobile_number || '').toString().trim();
  const rawEmail = (email || '').toString().trim();
  const rawIdentifier = (identifier || '').toString().trim();

  // Check explicit 10-digit mobile first (handles clients that pass an email in mobile_number)
  const mobileSource = rawMobile && !rawMobile.includes('@') ? rawMobile : (!rawIdentifier.includes('@') ? rawIdentifier : '');
  const cleanMobile = mobileSource.replace(/[^0-9]/g, '');
  if (cleanMobile.length >= 10) {
    return { type: 'mobile', value: cleanMobile.slice(-10) };
  }

  const emailCandidate = [rawEmail, rawMobile, rawIdentifier].find(v => v.includes('@'));
  if (emailCandidate) {
    return { type: 'email', value: emailCandidate.toLowerCase() };
  }

  return null;
}

async function findAccountByQuery(query, role) {
  const filter = query.type === 'email' ? { email: query.value } : { mobile_number: query.value };
  const preferPartner = role === 'partner';
  const primaryModel = preferPartner ? DeliveryPerson : Profile;
  const secondaryModel = preferPartner ? Profile : DeliveryPerson;

  let account = await primaryModel.findOne(filter);
  if (account) {
    return { account, foundRole: preferPartner ? 'partner' : 'customer' };
  }

  account = await secondaryModel.findOne(filter);
  if (account) {
    return { account, foundRole: preferPartner ? 'customer' : 'partner' };
  }

  return { account: null, foundRole: role || 'customer' };
}

async function validateResetOtp(account, cleanOtp) {
  if (!account.reset_otp) {
    return { valid: false, status: 400, error: 'Invalid or expired OTP. Please request a new OTP.' };
  }

  if (account.reset_otp_expires_at && new Date() > new Date(account.reset_otp_expires_at)) {
    return { valid: false, status: 400, error: 'OTP has expired. Please request a new OTP.' };
  }

  if (account.reset_otp !== cleanOtp) {
    const attempts = (account.reset_otp_attempts || 0) + 1;
    account.reset_otp_attempts = attempts;
    if (attempts >= MAX_RESET_OTP_ATTEMPTS) {
      account.reset_otp = null;
      account.reset_otp_expires_at = null;
      account.reset_otp_attempts = 0;
      await account.save();
      return { valid: false, status: 429, error: 'Too many invalid OTP attempts. Please request a new OTP.' };
    }
    await account.save();
    const remaining = MAX_RESET_OTP_ATTEMPTS - attempts;
    return { valid: false, status: 400, error: `Invalid OTP entered. ${remaining} attempt(s) remaining.` };
  }

  return { valid: true };
}

// ✅ POST /api/profile/forgot-password/send-otp — Look up user by mobile number or email, and dispatch OTP to registered email
router.post('/forgot-password/send-otp', sendOtpRateLimiter, async (req, res) => {
  try {
    const { mobile_number, email, identifier, role } = req.body;
    const rawInput = (email || mobile_number || identifier || '').toString().trim();
    if (!rawInput) {
      return res.status(400).json({ error: 'Please enter your registered email ID or mobile number' });
    }

    const query = extractLookupQuery({ mobile_number, email, identifier });
    if (!query) {
      return res.status(400).json({ error: 'Please enter a valid email ID or 10-digit mobile number' });
    }

    const { account, foundRole } = await findAccountByQuery(query, role);
    if (!account) {
      const label = query.type === 'email' ? 'email' : 'mobile number';
      return res.status(404).json({ error: `No registered account found with ${label}: ${query.value}` });
    }

    // Enforce per-account resend cooldown to prevent email spam
    if (account.reset_otp_sent_at) {
      const elapsedMs = Date.now() - new Date(account.reset_otp_sent_at).getTime();
      if (elapsedMs < OTP_RESEND_COOLDOWN_MS) {
        const retryAfterSeconds = Math.ceil((OTP_RESEND_COOLDOWN_MS - elapsedMs) / 1000);
        res.set('Retry-After', String(retryAfterSeconds));
        return res.status(429).json({
          error: `Please wait ${retryAfterSeconds}s before requesting another OTP.`,
          retry_after_seconds: retryAfterSeconds
        });
      }
    }

    let targetEmail = (account.email || '').toString().trim().toLowerCase();
    if ((!targetEmail || !targetEmail.includes('@')) && account.mobile_number) {
      const altModel = foundRole === 'partner' ? Profile : DeliveryPerson;
      const altAccount = await altModel.findOne({ mobile_number: account.mobile_number });
      if (altAccount?.email && altAccount.email.includes('@')) {
        targetEmail = altAccount.email.toString().trim().toLowerCase();
        account.email = targetEmail;
      }
    }

    if (!targetEmail || !targetEmail.includes('@')) {
      if (email && email.toString().trim().includes('@')) {
        targetEmail = email.toString().trim().toLowerCase();
        account.email = targetEmail;
      } else {
        return res.status(400).json({
          error: 'No email address is linked to this mobile number in database. Please enter your email ID to link and receive OTP.',
          needs_email: true,
          mobile_number: account.mobile_number
        });
      }
    }

    const otp = generateOTP();
    account.reset_otp = otp;
    account.reset_otp_expires_at = new Date(Date.now() + OTP_EXPIRY_MS);
    account.reset_otp_sent_at = new Date();
    account.reset_otp_attempts = 0;
    await account.save();

    // Dispatch email in background so the mobile app gets an instant response (< 500ms)
    sendEmailOtp(targetEmail, otp).catch(err => {
      console.error(`⚠️ [EMAIL OTP DISPATCH ERROR] to ${targetEmail}:`, err.message);
    });

    const masked = maskEmail(targetEmail);
    res.json({
      success: true,
      message: `Password reset OTP has been sent to your registered email (${masked})`,
      masked_email: masked,
      mobile_number: account.mobile_number,
      role: foundRole,
      name: account.name || ''
    });
  } catch (err) {
    console.error('Forgot password send OTP error:', err);
    res.status(500).json({ error: 'Failed to send OTP: ' + err.message });
  }
});

// ✅ POST /api/profile/forgot-password/verify-otp — Verify entered email OTP
router.post('/forgot-password/verify-otp', verifyOtpRateLimiter, async (req, res) => {
  try {
    const { mobile_number, email, identifier, otp, role } = req.body;
    if (!otp) {
      return res.status(400).json({ error: 'OTP is required' });
    }

    const query = extractLookupQuery({ mobile_number, email, identifier });
    if (!query) {
      return res.status(400).json({ error: 'Mobile number or email is required' });
    }

    const { account } = await findAccountByQuery(query, role);
    if (!account) {
      return res.status(404).json({ error: 'Account not found' });
    }

    const check = await validateResetOtp(account, otp.toString().trim());
    if (!check.valid) {
      return res.status(check.status).json({ error: check.error });
    }

    res.json({
      success: true,
      message: 'OTP verified successfully'
    });
  } catch (err) {
    console.error('Forgot password verify OTP error:', err);
    res.status(500).json({ error: 'Failed to verify OTP: ' + err.message });
  }
});

// ✅ POST /api/profile/forgot-password/reset-password — Set new password with OTP
router.post('/forgot-password/reset-password', verifyOtpRateLimiter, async (req, res) => {
  try {
    const { mobile_number, email, identifier, otp, new_password, role } = req.body;
    if (!otp || !new_password) {
      return res.status(400).json({ error: 'OTP and new password are required' });
    }

    const cleanPass = new_password.toString().trim();
    if (cleanPass.length < 4) {
      return res.status(400).json({ error: 'Password must be at least 4 characters long' });
    }

    const query = extractLookupQuery({ mobile_number, email, identifier });
    if (!query) {
      return res.status(400).json({ error: 'Mobile number or email is required' });
    }

    const { account, foundRole } = await findAccountByQuery(query, role);
    if (!account) {
      return res.status(404).json({ error: 'Account not found' });
    }

    const check = await validateResetOtp(account, otp.toString().trim());
    if (!check.valid) {
      return res.status(check.status).json({ error: check.error });
    }

    account.password = await hashPassword(cleanPass);
    account.reset_otp = null;
    account.reset_otp_expires_at = null;
    account.reset_otp_sent_at = null;
    account.reset_otp_attempts = 0;
    await account.save();

    console.log(`✅ [PASSWORD RESET SUCCESS] Mobile: ${account.mobile_number}, Email: ${maskEmail(account.email)}, Role: ${foundRole}`);

    res.json({
      success: true,
      message: 'Password has been reset successfully! You can now log in with your new password.',
      role: foundRole,
      mobile_number: account.mobile_number,
      masked_email: maskEmail(account.email)
    });
  } catch (err) {
    console.error('Forgot password reset error:', err);
    res.status(500).json({ error: 'Failed to reset password: ' + err.message });
  }
});

// POST /api/profile/fcm-token - Register/refresh customer FCM token (backward compatible)
router.post('/fcm-token', async (req, res) => {
  try {
    const userId = (req.body.user_id || '').toString().trim();
    const mobile = (req.body.mobile_number || req.body.phone || '').toString().trim();
    const fcmToken = (req.body.fcm_token || '').toString().trim();

    if (!fcmToken) {
      return res.status(400).json({ error: 'fcm_token is required' });
    }
    if (!userId && !mobile) {
      return res.status(400).json({ error: 'user_id or mobile_number is required' });
    }

    const orList = [];
    if (userId) orList.push({ user_id: userId });
    if (mobile) orList.push({ mobile_number: mobile });

    // Remove token from any other customer account on this same device first
    await Profile.updateMany(
      { $nor: orList, $or: [{ fcm_tokens: fcmToken }, { fcm_token: fcmToken }] },
      { $pull: { fcm_tokens: fcmToken } }
    );
    await Profile.updateMany(
      { $nor: orList, fcm_token: fcmToken },
      { $set: { fcm_token: null } }
    );

    const updated = await Profile.findOneAndUpdate(
      { $or: orList },
      {
        $set: { fcm_token: fcmToken },
        $addToSet: { fcm_tokens: fcmToken }
      },
      { new: true }
    ).select('user_id');

    if (!updated) {
      return res.status(404).json({ error: 'Customer profile not found' });
    }

    res.json({ success: true, user_id: updated.user_id });
  } catch (err) {
    console.error('Save customer FCM token error:', err);
    res.status(500).json({ error: 'Failed to save FCM token: ' + err.message });
  }
});

// DELETE /api/profile/fcm-token - Unregister customer FCM token on logout
router.delete('/fcm-token', async (req, res) => {
  try {
    const fcmToken = (req.body?.fcm_token || req.query?.fcm_token || '').toString().trim();
    const userId = (req.body?.user_id || req.query?.user_id || '').toString().trim();
    if (!fcmToken) {
      return res.json({ success: true });
    }
    const filter = userId ? { user_id: userId } : { $or: [{ fcm_tokens: fcmToken }, { fcm_token: fcmToken }] };
    await Profile.updateMany(filter, { $pull: { fcm_tokens: fcmToken } });
    await Profile.updateMany({ ...filter, fcm_token: fcmToken }, { $set: { fcm_token: null } });
    res.json({ success: true });
  } catch (err) {
    console.error('Remove customer FCM token error:', err);
    res.status(500).json({ error: 'Failed to remove FCM token: ' + err.message });
  }
});

module.exports = router;
