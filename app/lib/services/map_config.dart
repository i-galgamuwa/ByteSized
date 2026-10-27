import 'package:flutter/material.dart';

/// Styling shared by the live route and the read-only shift map.
class LiveMapConfig {
  const LiveMapConfig._();

  static const tileUrl =
      'https://tile.openstreetmap.org/{z}/{x}/{y}.png';
  static const tileSubdomains = <String>[];
  static const userAgentPackageName = 'ByteSizedTracker/1.0';
  static const routeColor = Colors.white;
  static const routeWidth = 4.5;
  static const routeGlowColor = Color(0x992563EB);
  static const routeGlowWidth = 10.0;
  static const mapTint = Color(0x250F172A);
}
