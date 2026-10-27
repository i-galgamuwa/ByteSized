import 'package:flutter/material.dart';

/// All app colors live here to ensure consistent visual language across the mobile app.
/// Styled to match the TrackPoint Manager Dashboard (Tailwind Slate, Dark Gray & Electric Blue).
class AppColors {
  // Backgrounds matching Dashboard sidebar (#111827) and main ink (#0F172A)
  static const backgroundTop = Color(0xFF111827);    // Gray 900
  static const backgroundBottom = Color(0xFF0F172A); // Slate 900
  static const background = Color(0xFF0F172A);

  // Cards & Surfaces matching Dashboard card layers
  static const card = Color(0xFF1E293B);             // Slate 800
  static const cardHighlight = Color(0xFF334155);    // Slate 700 / subtle border

  // Text colors
  static const cream = Color(0xFFF8FAFC);            // Slate 50 (clean crisp high-contrast text)
  static const muted = Color(0xFF94A3B8);            // Slate 400 (secondary / metadata text)

  // Brand Accents
  static const accent = Color(0xFF2563EB);           // Blue 600 (Dashboard primary accent)
  static const accentHover = Color(0xFF1D4ED8);      // Blue 700
  static const gold = Color(0xFF38BDF8);             // Sky 400 (Highlight text, icons, chart lines)

  // Status Colors matching Dashboard badges
  static const verified = Color(0xFF0D9488);         // Teal 600 (Verified visits)
  static const pending = Color(0xFFD97706);          // Amber 600 (Pending sync / waiting)
  static const error = Color(0xFFEF4444);            // Red 500 (Errors / Stop Tracking)

  // Button text
  static const buttonText = Color(0xFFFFFFFF);

  static const gradient = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [backgroundTop, backgroundBottom],
  );
}
