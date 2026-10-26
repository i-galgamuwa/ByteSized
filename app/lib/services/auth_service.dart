import 'package:shared_preferences/shared_preferences.dart';
import 'api_client.dart';

class AuthUser {
  const AuthUser({
    required this.driverId,
    required this.name,
    this.username = '',
    this.role = 'REP',
  });

  final String driverId;
  final String name;
  final String username;
  final String role;
}

class AuthService {
  static const _keyDriverId = 'driver_id';
  static const _keyDriverName = 'driver_name';
  static const _keyUsername = 'user_username';
  static const _keyRole = 'user_role';

  Future<AuthUser?> login(String username, String password) async {
    try {
      final response = await ApiClient.post('/auth/login', body: {
        'username': username.trim(),
        'password': password,
      });

      final token = response['token'];
      final userJson = response['user'];

      await ApiClient.saveToken(token);

      final user = AuthUser(
        driverId: userJson['id'].toString(),
        name: userJson['fullName'] ?? username,
        username: userJson['username'] ?? username,
        role: userJson['role'] ?? 'REP',
      );
      await saveSession(user);
      return user;
    } on ApiException catch (e) {
      throw Exception(e.message);
    } catch (e) {
      throw Exception('Could not connect to server (${ApiClient.baseUrl}). Please verify the server address.');
    }
  }

  Future<void> saveSession(AuthUser user) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_keyDriverId, user.driverId);
    await prefs.setString(_keyDriverName, user.name);
    await prefs.setString(_keyUsername, user.username);
    await prefs.setString(_keyRole, user.role);
  }

  Future<AuthUser?> currentUser() async {
    final token = await ApiClient.getToken();
    if (token == null) return null;

    final prefs = await SharedPreferences.getInstance();
    final driverId = prefs.getString(_keyDriverId);
    final name = prefs.getString(_keyDriverName);
    final username = prefs.getString(_keyUsername) ?? '';
    final role = prefs.getString(_keyRole) ?? 'REP';

    if (driverId == null || name == null || driverId.isEmpty) {
      return null;
    }

    return AuthUser(
      driverId: driverId,
      name: name,
      username: username,
      role: role,
    );
  }

  Future<AuthUser?> refreshProfile() async {
    try {
      final json = await ApiClient.get('/users/me');
      if (json != null) {
        final user = AuthUser(
          driverId: json['id'].toString(),
          name: json['fullName'] ?? '',
          username: json['username'] ?? '',
          role: json['role'] ?? 'REP',
        );
        await saveSession(user);
        return user;
      }
    } catch (_) {}
    return currentUser();
  }

  Future<void> logout() async {
    await ApiClient.clearToken();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_keyDriverId);
    await prefs.remove(_keyDriverName);
    await prefs.remove(_keyUsername);
    await prefs.remove(_keyRole);
  }
}
