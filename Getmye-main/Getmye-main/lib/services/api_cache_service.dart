import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

/// Lightweight local JSON cache backed by SharedPreferences.
/// All operations fail silently so cache errors never interrupt normal app flows.
class ApiCacheService {
  static const String _prefix = 'api_cache_v1_';

  static Future<dynamic> getJson(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_prefix$key');
      if (raw == null || raw.isEmpty) return null;
      return json.decode(raw);
    } catch (_) {
      return null;
    }
  }

  static Future<void> setJson(String key, dynamic value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('$_prefix$key', json.encode(value));
    } catch (_) {
      // Ignore cache write errors
    }
  }

  static Future<void> remove(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('$_prefix$key');
    } catch (_) {}
  }

  static Future<void> clearAll() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final keys = prefs.getKeys().where((k) => k.startsWith(_prefix)).toList();
      for (final k in keys) {
        await prefs.remove(k);
      }
    } catch (_) {}
  }
}
