// BilPark App - Global Constants
// All shared configuration values are defined here.
// API adresi derleme zamanında verilir: --dart-define=API_BASE=...

class AppConstants {
  AppConstants._(); // Prevent instantiation

  // --- API ---
  static const String apiBase = String.fromEnvironment('API_BASE', defaultValue: 'https://bilpark-api-rtdl.onrender.com/api');
  static const String baseUrl = "$apiBase/parking";

  // --- Auth State (token ApiClient'ta, SharedPreferences'ta saklanır) ---
  static String? currentUser;
  static String? currentRole;
  static Map<String, dynamic>? assignedZone; // ADMIN için null

  /// Telefonda bekleyen kayıt bu oturumun kullanıcısına mı ait? Ortak telefonda başkasının kaydı onun adıyla bekler:
  /// gönderilmez, sorgulanmaz, silinmez. Sahibi yazılmamış (eski sürüm) kayıt herkesindir.
  static bool isMine(String? username) => currentUser == null || username == null || username == currentUser;

  // --- Auth Helpers ---
  static void clearAuth() {
    currentUser = null;
    currentRole = null;
    assignedZone = null;
  }

  // --- App Info ---
  static const String appName = "BilPark";
  static const String companyName = "BilPark Bilişim A.Ş.";
}
