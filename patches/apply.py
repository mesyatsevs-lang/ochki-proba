#!/usr/bin/env python3
"""Патчи к примеру Meta CameraAccess для пробы ochki-proba.

Запуск: python3 patches/apply.py <путь к samples/CameraAccess>
1) уход в фон не закрывает сессию и поток;
2) журнал SpikeLog (кадры, заряд, тепло, состояние приложения, события);
3) Info.plist: папка Documents видна в «Файлах», имя приложения «Очки проба»;
4) транспорт Bluetooth Classic вместо Wi-Fi-join (ветка classic, 05.12.2026).
Каждая замена проверяется на ровно одно совпадение: изменился пример — скрипт падает, а не молчит.
"""
import pathlib
import plistlib
import sys

root = pathlib.Path(sys.argv[1])
vm_path = root / "CameraAccess" / "ViewModels" / "CameraViewModel.swift"
src = vm_path.read_text(encoding="utf-8")


def rep(old: str, new: str) -> None:
    global src
    n = src.count(old)
    if n != 1:
        raise SystemExit(f"ожидалось 1 совпадение, найдено {n}: {old[:70]!r}")
    src = src.replace(old, new)


# 1. Фон: не закрывать сессию.
rep(
    """  private func handleDidEnterBackground() {
    guard hasSession, hasStream, sessionState != .stopping else { return }

    beginBackgroundStopErrorSuppression()
    endSession()
  }""",
    """  private func handleDidEnterBackground() {
    // SPIKE (ochki-proba): сессию и поток в фоне не закрываем, меряем, сколько они живут.
    SpikeLog.shared.event("didEnterBackground session=\\(hasSession) stream=\\(hasStream) recording=\\(isRecording)")
  }""",
)

# 2. Счётчик кадров.
rep(
    "      self.appendVideoFrame(frame)\n",
    "      self.appendVideoFrame(frame)\n      SpikeLog.shared.frame()\n",
)

# 3. События потока, сессии, ошибок, записи.
rep(
    "  private func handleStreamStateChange(_ state: StreamState) {\n    streamState = state\n",
    "  private func handleStreamStateChange(_ state: StreamState) {\n    SpikeLog.shared.event(\"stream \\(state)\")\n    streamState = state\n",
)
rep(
    "  private func handleSessionStateChange(_ state: DeviceSessionState) {\n    sessionState = state\n",
    "  private func handleSessionStateChange(_ state: DeviceSessionState) {\n    SpikeLog.shared.event(\"session \\(state)\")\n    sessionState = state\n",
)
rep(
    "  private func handleStreamError(_ error: StreamError) {\n",
    "  private func handleStreamError(_ error: StreamError) {\n    SpikeLog.shared.event(\"streamError \\(error)\")\n",
)
rep(
    "  private func handleSessionError(_ error: DeviceSessionError) {\n",
    "  private func handleSessionError(_ error: DeviceSessionError) {\n    SpikeLog.shared.event(\"sessionError \\(error)\")\n",
)
rep(
    "  func toggleRecording() {\n",
    "  func toggleRecording() {\n    SpikeLog.shared.event(\"toggleRecording wasRecording=\\(isRecording)\")\n",
)

# 4. Сам журнал — дописывается в конец того же файла, чтобы не трогать project.pbxproj.
src += (pathlib.Path(__file__).parent / "SpikeLog.swift.txt").read_text(encoding="utf-8")
vm_path.write_text(src, encoding="utf-8")

# 5. Info.plist.
plist_path = root / "CameraAccess" / "Info.plist"
info = plistlib.loads(plist_path.read_bytes())
info["UIFileSharingEnabled"] = True
info["LSSupportsOpeningDocumentsInPlace"] = True
info["CFBundleDisplayName"] = "Очки проба"

# 6. SPIKE (classic, 05.12.2026): транспорт Bluetooth Classic вместо Wi-Fi-join.
#    Рецепт сотрудника Meta в issue #354 (для SDK 1.0.x): добавить external-accessory в
#    UIBackgroundModes, добавить UISupportedExternalAccessoryProtocols с com.meta.ar.wearable,
#    убрать NSBonjourServices и NSLocalNetworkUsageDescription, Bluetooth-ключи оставить.
#    Прошивка очков 129.0.0.295.378 < V130 (минимум SDK 1.1.0) — остаёмся на SDK 1.0.1.
assert "NSLocalNetworkUsageDescription" in info, "в примере нет Wi-Fi-ключа LocalNetwork — рецепт неприменим, пример изменился"
assert "NSBonjourServices" in info, "в примере нет Bonjour — рецепт неприменим, пример изменился"
modes = info.get("UIBackgroundModes", [])
assert "bluetooth-central" in modes, "нет bluetooth-central — рецепт рассчитан на пример с ним"
assert "external-accessory" not in modes, "external-accessory уже есть — Classic уже включён?"
del info["NSLocalNetworkUsageDescription"]
del info["NSBonjourServices"]
if "external-accessory" not in modes:
    modes.append("external-accessory")
info["UIBackgroundModes"] = modes
info["UISupportedExternalAccessoryProtocols"] = ["com.meta.ar.wearable"]
assert "NSBluetoothAlwaysUsageDescription" in info, "нет NSBluetoothAlwaysUsageDescription"
plist_path.write_bytes(plistlib.dumps(info))

print("патчи применены:", vm_path, plist_path)
print("транспорт: Bluetooth Classic (external-accessory + com.meta.ar.wearable, Wi-Fi-ключи убраны)")
