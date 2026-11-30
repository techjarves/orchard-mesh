import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:path_provider/path_provider.dart';

Future<String> defaultDeviceLabel() async {
  final info = DeviceInfoPlugin();
  try {
    if (Platform.isIOS) return (await info.iosInfo).modelName;
    if (Platform.isAndroid) return (await info.androidInfo).model;
    if (Platform.isMacOS) return (await info.macOsInfo).computerName;
  } catch (_) {
    // A host name remains available when native device information is absent.
  }
  final hostname = Platform.localHostname.trim().replaceFirst(
    RegExp(r'\.local$'),
    '',
  );
  if (hostname.isNotEmpty && hostname != 'localhost') return hostname;
  if (Platform.isIOS) return 'Apple device';
  if (Platform.isAndroid) return 'Android device';
  if (Platform.isMacOS) return 'Mac';
  return 'Windows PC';
}

Future<File> _labelFile() async {
  final directory = await getApplicationSupportDirectory();
  await directory.create(recursive: true);
  return File('${directory.path}/worker-name.txt');
}

Future<String?> readWorkerLabel() async {
  try {
    final name = (await (await _labelFile()).readAsString()).trim();
    return name.isEmpty || name.length > 64 ? null : name;
  } on FileSystemException {
    return null;
  }
}

Future<void> saveWorkerLabel(String label) async {
  await (await _labelFile()).writeAsString(label, flush: true);
}
