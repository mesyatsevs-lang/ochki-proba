#!/usr/bin/env python3
"""Патчи к примеру Meta CameraAccess для пробы ochki-proba.

Запуск: python3 patches/apply.py <путь к samples/CameraAccess>
1) уход в фон не закрывает сессию и поток;
2) журнал SpikeLog (кадры, заряд, тепло, состояние приложения, события);
   с ветки live-online — заодно перехват кадра в конвейер BroVision;
3) Info.plist: папка Documents видна в «Файлах», имя приложения «Очки проба»;
4) транспорт Bluetooth Classic вместо Wi-Fi-join (ветка classic, 05.12.2026);
5) live-online (12.12.2026): ядро BroVisionCore + панель «Бро-видение»
   дописываются в CameraViewModel.swift, поверх экрана камеры — панель.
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

# 2. Счётчик кадров + перехват кадра в конвейер BroVision (live-online).
#    Вызов стоит в той же замыкании videoFramePublisher.listen, где frame в области
#    видимости и есть .sampleBuffer; до нажатия «Старт» на панели capture() выходит
#    сразу — по умолчанию ничего не декодируется и не отправляется.
rep(
    "      self.appendVideoFrame(frame)\n",
    "      self.appendVideoFrame(frame)\n"
    "      SpikeLog.shared.frame()\n"
    "      BroVisionBridge.shared.capture(sampleBuffer: frame.sampleBuffer)\n",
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

# 4b. live-online: ядро BroVisionCore и адаптер дописываются туда же — по одному
#     файлу, с проверкой полного состава: пропал файл — падаем, а не собираем
#     приложение без конвейера.
core_dir = pathlib.Path(__file__).parent.parent / "brovision" / "Sources" / "BroVisionCore"
expected_core = [
    "BVModels.swift", "BVJPEG.swift", "BVPipeline.swift",
    "BVWire.swift", "BVGateway.swift", "BVLiveLink.swift",
    # 13.12: идентичность устройства (Keychain + v3 подпись) и аудио (микрофон/звук)
    "BVDeviceIdentity.swift", "BVAudio.swift",
]
present = sorted(p.name for p in core_dir.glob("*.swift"))
assert present == sorted(expected_core), (
    f"состав BroVisionCore не тот, что ожидает патч: {present}"
)
for name in expected_core:
    src += (core_dir / name).read_text(encoding="utf-8")
src += (pathlib.Path(__file__).parent / "BroVisionApp.swift.txt").read_text(encoding="utf-8")
vm_path.write_text(src, encoding="utf-8")

# 4c. Панель «Бро-видение» поверх экрана камеры.
main_view = root / "CameraAccess" / "Views" / "MainAppView.swift"
mv = main_view.read_text(encoding="utf-8")


def rep_mv(old: str, new: str) -> None:
    global mv
    n = mv.count(old)
    if n != 1:
        raise SystemExit(f"MainAppView: ожидалось 1 совпадение, найдено {n}: {old[:70]!r}")
    mv = mv.replace(old, new)


rep_mv(
    "      CameraView(wearables: wearables, wearablesVM: viewModel)\n",
    "      ZStack(alignment: .bottomLeading) {\n"
    "        CameraView(wearables: wearables, wearablesVM: viewModel)\n"
    "        BroVisionPanelView()\n"
    "      }\n",
)
main_view.write_text(mv, encoding="utf-8")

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
# live-online: локальный ws://127.0.0.1 для отладки шлюза без TLS (wss работает и так)
ats = info.get("NSAppTransportSecurity", {})
ats["NSAllowsLocalNetworking"] = True
info["NSAppTransportSecurity"] = ats
# live-online (13.12): микрофон для голосового Бро. В примере Meta ключ уже есть —
# оставляем его описание; добавляем только если образец вдруг придёт без ключа
# (CI-шаг «Проверка IPA» отдельно проверяет наличие ключа в готовой сборке).
if "NSMicrophoneUsageDescription" not in info:
    info["NSMicrophoneUsageDescription"] = (
        "Голосовой Бро: микрофон нужен, чтобы говорить с ассистентом и получать ответы вслух."
    )
plist_path.write_bytes(plistlib.dumps(info))

print("патчи применены:", vm_path, plist_path, main_view)
print("транспорт: Bluetooth Classic (external-accessory + com.meta.ar.wearable, Wi-Fi-ключи убраны)")
print("brovision: ядро + панель «Бро-видение» дописаны, кадры идут в конвейер после «Старт» на панели")
