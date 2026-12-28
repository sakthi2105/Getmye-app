const dns = require('dns');
if (dns.setDefaultResultOrder) {
  dns.setDefaultResultOrder('ipv4first');
}

const http = require('http');
const express = require('express');
const compression = require('compression');
const cors = require('cors');
require('dotenv').config();

const profileRoutes = require('./routes/profile');
const addressRouter = require('./routes/address');
const editProfileRoutes = require('./routes/editp');
const proRoutes = require('./routes/pro');
const deliveryPersonRoutes = require('./routes/deliveryPerson');
const pendingKYC = require('./routes/getPendingKYC');
const orderRoutes = require('./routes/order');
const billRoutes = require('./routes/bill');
const paymentRoutes = require('./routes/payment');
const trackingRoutes = require('./routes/tracking');
const supportRoutes = require('./routes/support');
const bannerRoutes = require('./routes/banner');
const quickCravingRoutes = require('./routes/quickCraving');
const preferredHotelRoutes = require('./routes/preferredHotel');
const foodSuggestionRoutes = require('./routes/foodSuggestion');
const appScheduleRoutes = require('./routes/appSchedule');
const appVersionRoutes = require('./routes/appVersion');
const scheduledNotificationsRoutes = require('./routes/scheduledNotifications');

const app = express();
const PORT = process.env.PORT || 5000;

app.use(compression());
app.use(cors());
app.use(express.json({ limit: '50mb' }));
app.use(express.urlencoded({ limit: '50mb', extended: true }));

app.use((req, res, next) => {
  console.log(`📡 [${new Date().toLocaleTimeString()}] ${req.method} ${req.originalUrl}`);
  next();
});

// API Routes
app.use('/api/profile', profileRoutes);
app.use('/api/address', addressRouter);
app.use('/api/editp', editProfileRoutes);
app.use('/api/pro', proRoutes);
app.use('/api/deliveryperson', deliveryPersonRoutes);
app.use('/api/getPersonByMobile', pendingKYC);
app.use('/api/getPendingKYC', pendingKYC);
app.use('/api/order', orderRoutes);
app.use('/api/bill', billRoutes);
app.use('/api/payment', paymentRoutes);
app.use('/api/tracking', trackingRoutes);
app.use('/api/support', supportRoutes);
app.use('/api/banner', bannerRoutes);
app.use('/api/quick-cravings', quickCravingRoutes);
app.use('/api/banner/cravings', quickCravingRoutes);
app.use('/api/preferred-hotels', preferredHotelRoutes);
app.use('/api/food-suggestions', foodSuggestionRoutes);
app.use('/api/app-schedule', appScheduleRoutes);
app.use('/api/app-version', appVersionRoutes);
app.use('/api/scheduled-notifications', scheduledNotificationsRoutes);

// Serve Privacy Policy & Help (for Play Store & Web View)
app.use(express.static(require('path').join(__dirname, 'public')));
app.get('/privacy-policy', (req, res) => {
  res.sendFile(require('path').join(__dirname, 'public', 'privacy-policy.html'));
});
app.get('/help', (req, res) => {
  res.sendFile(require('path').join(__dirname, 'public', 'help.html'));
});
app.get(['/terms', '/terms-and-conditions'], (req, res) => {
  res.sendFile(require('path').join(__dirname, 'public', 'terms.html'));
});

// Health check endpoint
app.get('/api/health', (req, res) => {
  res.json({ status: 'OK', database: 'MongoDB', timestamp: new Date() });
});

// 404 handler for unknown routes (always return JSON, never HTML)
app.use((req, res) => {
  res.status(404).json({ error: `Route not found: ${req.method} ${req.originalUrl}` });
});

// Global error handler (always return JSON, never HTML)
app.use((err, req, res, next) => {
  console.error('Unhandled server error:', err);
  res.status(err.status || 500).json({ error: err.message || 'Internal server error' });
});

// Initialize Database connection
require('./db');

// Background Dispatch Runner: Checks for order assignment timeouts & waiting customer alerts every 1.5 seconds
const { checkAndReassignExpiredOrders, checkAndNotifyWaitingCustomersIfPartnerAvailable } = require('./services/orderDispatchService');
const { processDueScheduledNotifications } = require('./services/scheduledNotificationService');
setInterval(async () => {
  try {
    await checkAndReassignExpiredOrders();
    await checkAndNotifyWaitingCustomersIfPartnerAvailable();
  } catch (err) {
    console.error('Background order dispatch ticker error:', err.message);
  }
}, 1500);

setInterval(() => {
  processDueScheduledNotifications().catch(() => {});
}, 10000);

const { initSocket } = require('./services/socketService');
const { getMessaging } = require('./services/fcmService');
getMessaging();
const server = http.createServer(app);
initSocket(server);

server.listen(PORT, '0.0.0.0', () => {
  console.log(`[Server] Running on port ${PORT}`);
});

module.exports = app;
