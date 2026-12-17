/// 非 Android 平台的通知权限空实现。
Future<bool> isNotificationEnabled() async => true;

Future<bool> openNotificationSettings() async => false;
