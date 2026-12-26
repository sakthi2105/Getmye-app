const express = require('express');
const router = express.Router();
const AppVersion = require('../models/AppVersion');

const PLAY_STORE_URL = 'https://play.google.com/store/apps/details?id=com.getmye.app';

function compareSemver(v1 = '0.0.0', v2 = '0.0.0') {
  const p1 = String(v1).split('+')[0].split('.').map(n => parseInt(n, 10) || 0);
  const p2 = String(v2).split('+')[0].split('.').map(n => parseInt(n, 10) || 0);
  const len = Math.max(p1.length, p2.length, 3);
  for (let i = 0; i < len; i++) {
    const a = p1[i] || 0;
    const b = p2[i] || 0;
    if (a > b) return 1;
    if (a < b) return -1;
  }
  return 0;
}

async function getOrCreateVersionConfig() {
  const configuredMinVer = (process.env.MIN_APP_VERSION || '1.0.10').trim();
  const configuredLatestVer = (process.env.LATEST_APP_VERSION || configuredMinVer).trim();
  const configuredMinBuild = parseInt(process.env.MIN_APP_BUILD_NUMBER, 10) || 12;
  const configuredLatestBuild = parseInt(process.env.LATEST_APP_BUILD_NUMBER, 10) || configuredMinBuild;
  const configuredForce = process.env.FORCE_APP_UPDATE !== 'false';

  let config = await AppVersion.findOne({ config_id: 'DEFAULT_APP_VERSION' });
  if (!config) {
    config = new AppVersion({
      config_id: 'DEFAULT_APP_VERSION',
      min_version: configuredMinVer,
      latest_version: configuredLatestVer,
      min_build_number: configuredMinBuild,
      latest_build_number: configuredLatestBuild,
      force_update: configuredForce,
      play_store_url: PLAY_STORE_URL
    });
    await config.save();
  } else {
    // Automatically upgrade stored policy if env/code baseline is bumped for a new release
    let dirty = false;
    if ((config.min_build_number || 0) < configuredMinBuild) {
      config.min_build_number = configuredMinBuild;
      dirty = true;
    }
    if ((config.latest_build_number || 0) < configuredLatestBuild) {
      config.latest_build_number = configuredLatestBuild;
      dirty = true;
    }
    if (compareSemver(config.min_version || '0.0.0', configuredMinVer) < 0) {
      config.min_version = configuredMinVer;
      dirty = true;
    }
    if (compareSemver(config.latest_version || '0.0.0', configuredLatestVer) < 0) {
      config.latest_version = configuredLatestVer;
      dirty = true;
    }
    if (!config.play_store_url || config.play_store_url.trim() !== PLAY_STORE_URL) {
      config.play_store_url = PLAY_STORE_URL;
      dirty = true;
    }
    if (dirty && configuredForce) {
      config.force_update = true;
    }
    if (dirty) {
      config.updated_at = new Date();
      await config.save();
    }
  }
  return config;
}

// GET /api/app-version/status?version=1.0.4&build=6
router.get('/status', async (req, res) => {
  res.set('Cache-Control', 'no-store, no-cache, must-revalidate, proxy-revalidate');
  try {
    const config = await getOrCreateVersionConfig();
    const clientVersion = (req.query.version || '').toString().trim();
    const clientBuildRaw = req.query.build !== undefined ? parseInt(req.query.build, 10) : NaN;
    const hasClientBuild = !Number.isNaN(clientBuildRaw) && clientBuildRaw > 0;

    let updateRequired = false;
    if (config.force_update) {
      if (hasClientBuild && config.min_build_number > 0) {
        updateRequired = clientBuildRaw < config.min_build_number;
      }
      if (!updateRequired && clientVersion) {
        updateRequired = compareSemver(clientVersion, config.min_version) < 0;
      }
    }

    res.json({
      success: true,
      min_version: config.min_version,
      latest_version: config.latest_version,
      min_build_number: config.min_build_number,
      latest_build_number: config.latest_build_number,
      force_update: config.force_update,
      update_required: updateRequired,
      play_store_url: config.play_store_url || PLAY_STORE_URL,
      title: config.title,
      message: config.message,
      updated_at: config.updated_at
    });
  } catch (err) {
    console.error('Error in /api/app-version/status:', err);
    // Fail-open so temporary DB/network issues never lock out users
    res.json({
      success: true,
      force_update: false,
      update_required: false,
      play_store_url: PLAY_STORE_URL,
      fallback: true
    });
  }
});

// GET /api/app-version/config — Fetch current version policy for Admin UI
router.get('/config', async (req, res) => {
  res.set('Cache-Control', 'no-store, no-cache, must-revalidate, proxy-revalidate');
  try {
    const config = await getOrCreateVersionConfig();
    res.json({ success: true, config });
  } catch (err) {
    console.error('Error fetching app version config:', err);
    res.status(500).json({ error: 'Failed to fetch app version config', details: err.message });
  }
});

// POST /api/app-version/update — Update forced-update policy & version numbers
router.post('/update', async (req, res) => {
  try {
    const {
      min_version,
      latest_version,
      min_build_number,
      latest_build_number,
      force_update,
      play_store_url,
      title,
      message
    } = req.body;

    const config = await getOrCreateVersionConfig();

    if (min_version !== undefined) config.min_version = String(min_version).trim();
    if (latest_version !== undefined) config.latest_version = String(latest_version).trim();
    if (min_build_number !== undefined) {
      const parsed = parseInt(min_build_number, 10);
      if (!Number.isNaN(parsed) && parsed > 0) config.min_build_number = parsed;
    }
    if (latest_build_number !== undefined) {
      const parsed = parseInt(latest_build_number, 10);
      if (!Number.isNaN(parsed) && parsed > 0) config.latest_build_number = parsed;
    }
    if (force_update !== undefined) config.force_update = Boolean(force_update);
    if (play_store_url !== undefined && String(play_store_url).trim()) {
      config.play_store_url = String(play_store_url).trim();
    }
    if (title !== undefined) config.title = String(title).trim();
    if (message !== undefined) config.message = String(message).trim();
    config.updated_at = new Date();

    await config.save();

    res.json({
      success: true,
      message: 'App version policy updated successfully!',
      config
    });
  } catch (err) {
    console.error('Error updating app version config:', err);
    res.status(500).json({ error: 'Failed to update app version config', details: err.message });
  }
});

module.exports = router;
