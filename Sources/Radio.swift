import CoreBluetooth
import Foundation

enum BridgeError: Error {
    case protocolFailure(String)
}

struct RemoteChoice: Identifiable, Equatable {
    let id: UUID
    let name: String

    var isXiaomi: Bool {
        let label = name.lowercased()
        return label.contains("小米") || label.contains("xiaomi") || label.contains("rc003") || label == "mi rc"
    }

    static func preferred(_ choices: [RemoteChoice], saved: UUID?) -> UUID? {
        if let saved { return choices.first { $0.id == saved }?.id }
        let known = choices.filter(\.isXiaomi)
        return known.count == 1 ? known.first?.id : nil
    }
}

// All delegate callbacks and timers run on the main run loop.
@MainActor
final class Radio: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    private let service = CBUUID(string: ATVVProtocol.serviceUUID)
    private var central: CBCentralManager?
    private var device: CBPeripheral?
    private var tx: CBCharacteristic?
    private var codec = ATVVProtocol()
    private var handshake: Timer?
    private var deadline: Timer?
    private var keepAlive: Timer?
    private var stream: UInt8 = 0
    private var pcm = [Int16]()
    private var enabled = false
    private enum Capture { case idle, opening, streaming }
    private var capture = Capture.idle
    private var active: Bool { capture != .idle }
    private var openTimeout: Timer?
    private var keyFallback: Timer?
    private var releaseFallback: Timer?
    private var awaitingVoiceRequest = false
    private var openedByKey = false
    private var testing = false
    var progress: (Int) -> Void = { _ in }
    private var notifying = Set<CBUUID>()
    private let rx = CBUUID(string: ATVVProtocol.rxUUID)
    private let control = CBUUID(string: ATVVProtocol.controlUUID)
    private var candidates = [UUID: RemoteChoice]()
    var choices: ([RemoteChoice]) -> Void = { _ in }
    var selected: UUID?
    var connected: (UUID) -> Void = { _ in }
    var micFailed: (String) -> Void = { _ in }
    private var retries = 0
    var status: (String) -> Void = { _ in }
    var begin: () -> Bool = { false }
    var finish: ([Int16]) -> Void = { _ in }
    var lost: () -> Void = {}

    func start() {
        enabled = true
        status("Checking Bluetooth…")
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        } else {
            discover()
        }
    }

    func stop() {
        enabled = false
        candidates.removeAll()
        choices([])
        reset()
        status("Off")
    }

    private func reset() {
        if central?.isScanning == true { central?.stopScan() }
        cancel()
        handshake?.invalidate()
        if let device {
            device.delegate = nil
            central?.cancelPeripheralConnection(device)
        }
        device = nil
        tx = nil
        notifying.removeAll()
        codec = ATVVProtocol()
        lost()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard enabled else { return }
        reset()
        discover()
    }

    private func discover() {
        guard enabled, let central, device == nil else { return }
        guard central.state == .poweredOn else {
            status(central.state == .unauthorized ? "Allow Bluetooth in System Settings" : "Turn on Bluetooth")
            return
        }
        let available = central.retrieveConnectedPeripherals(withServices: [service])
        for remote in available { remember(remote) }
        let choice = RemoteChoice.preferred(Array(candidates.values), saved: selected)
        if let remote = available.first(where: { $0.identifier == choice }) {
            connect(remote, central: central)
            return
        }
        if !central.isScanning { central.scanForPeripherals(withServices: [service]) }
        status(selected != nil ? "Wake the selected remote" :
               candidates.isEmpty ? "Searching for the voice service…" : "Select the remote in settings")
        retry()
    }

    private func remember(_ remote: CBPeripheral, advertised: String? = nil) {
        let candidate = RemoteChoice(id: remote.identifier, name: remote.name ?? advertised ?? "Voice remote")
        guard candidates[candidate.id] != candidate else { return }
        candidates[candidate.id] = candidate
        choices(candidates.values.sorted { $0.name < $1.name })
    }

    func select(_ id: UUID?) {
        selected = id
        guard enabled else { return }
        reset()
        discover()
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard enabled, central.isScanning, device == nil else { return }
        remember(peripheral, advertised: advertisementData[CBAdvertisementDataLocalNameKey] as? String)
        guard RemoteChoice.preferred(Array(candidates.values), saved: selected) == peripheral.identifier else { return }
        connect(peripheral, central: central)
    }

    private func connect(_ remote: CBPeripheral, central: CBCentralManager) {
        handshake?.invalidate()
        central.stopScan()
        device = remote
        status("Connecting…")
        central.connect(remote)
        handshake = timer(9) { $0.failed("Connection timed out") }
    }

    private func timer(_ seconds: Double, repeats: Bool = false,
                       _ fire: @escaping @MainActor @Sendable (Radio) -> Void) -> Timer {
        let timer = Timer(timeInterval: seconds, repeats: repeats) { [weak self] _ in
            MainActor.assumeIsolated { if let self { fire(self) } }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func retry() {
        handshake?.invalidate()
        handshake = timer(4) { $0.discover() }
    }

    private func failed(_ message: String) {
        Diagnostics.log.warning("Bluetooth connection interrupted: \(message, privacy: .public)")
        reset()
        status(message)
        if enabled { retry() }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === device else { return }
        peripheral.delegate = self
        peripheral.discoverServices([service])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral === device else { return }
        failed("Remote disconnected")
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral === device else { return }
        failed("Couldn’t connect")
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === device else { return }
        guard error == nil, let match = peripheral.services?.first(where: { $0.uuid == service }) else {
            failed("Voice service unavailable")
            return
        }
        peripheral.discoverCharacteristics(nil, for: match)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === device else { return }
        guard error == nil, let items = service.characteristics,
              let write = items.first(where: { $0.uuid == CBUUID(string: ATVVProtocol.txUUID) }),
              write.properties.contains(.write) || write.properties.contains(.writeWithoutResponse),
              let audio = items.first(where: { $0.uuid == rx }),
              let events = items.first(where: { $0.uuid == control }) else {
            failed("Voice characteristics unavailable")
            return
        }
        tx = write
        peripheral.setNotifyValue(true, for: audio)
        peripheral.setNotifyValue(true, for: events)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard peripheral === device else { return }
        guard error == nil, characteristic.isNotifying else { failed("Voice notifications failed"); return }
        guard notifying.insert(characteristic.uuid).inserted else { return }
        if notifying.contains(rx), notifying.contains(control), tx != nil {
            retries = 0
            negotiate()
        }
    }

    private func negotiate() {
        handshake?.invalidate()
        guard retries < 3 else { failed("Remote handshake failed"); return }
        retries += 1
        send(codec.getCapabilitiesCommand)
        handshake = timer(2) { $0.negotiate() }
    }

    private func send(_ command: Data) {
        guard let tx else { return }
        let mode: CBCharacteristicWriteType = tx.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        device?.writeValue(command, for: tx, type: mode)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === device else { return }
        guard error == nil, let data = characteristic.value else { failed("Voice stream interrupted"); return }
        receive(data, from: characteristic.uuid.uuidString)
    }

    func receive(_ data: Data, from uuid: String) {
        if uuid == ATVVProtocol.controlUUID {
            handle(codec.parseControl(data))
        } else if uuid == ATVVProtocol.rxUUID, active, let frame = codec.decodeAudio(data) {
            openTimeout?.invalidate()
            capture = .streaming
            let previous = pcm.count
            pcm.append(contentsOf: frame.samples)
            if previous == 0 || previous / 4000 != pcm.count / 4000 { progress(pcm.count) }
            if pcm.count >= 16_000 * 60 { complete(close: true) }
        }
    }

    private func handle(_ event: ATVVControlEvent) {
        switch event {
        case .capabilities(let caps):
            guard !active else { return }
            guard caps.selectedCodec == .adpcm16k, (try? codec.acceptCapabilities(caps)) != nil else {
                failed("Requires 16 kHz ADPCM")
                return
            }
            handshake?.invalidate()
            if let device { connected(device.identifier) }
            status("Connected")
        case .startSearch:
            keyFallback?.invalidate()
            if testing { return }
            if awaitingVoiceRequest {
                awaitingVoiceRequest = false
                return
            }
            if active { complete(close: true); return }
            openMicrophone()
        case .audioStart(_, let format, let id):
            guard active else { return }
            stream = id
            if format != .adpcm16k { failed("Unexpected voice format") }
        case .audioSync(let format, let sequence, let predictor, let index):
            guard active else { return }
            guard format == .adpcm16k else { failed("Unexpected voice format"); return }
            codec.applyAudioSync(codec: format, sequence: sequence, predictor: predictor, stepIndex: index)
        case .audioStop: complete(close: false)
        case .micOpenError:
            guard active else { return }
            cancel()
            micFailed("Remote microphone busy. Try again.")
        case .unknown: break
        }
    }

    // Firmware may report a voice hold through HID before the ATVV request.
    // Give ATVV priority, and consume a delayed request once for the same hold.
    func voiceButton(down: Bool) {
        keyFallback?.invalidate()
        releaseFallback?.invalidate()
        if down {
            guard !active else { return }
            keyFallback = timer(0.12) { $0.openFromButton() }
        } else if active && openedByKey {
            releaseFallback = timer(0.25) { $0.complete(close: true) }
        }
    }

    func openFromButton() {
        guard !active else { return }
        openMicrophone()
        awaitingVoiceRequest = active
        openedByKey = active
    }

    func testMicrophone() {
        guard !active else { return }
        openMicrophone()
        guard active else { return }
        testing = true
        deadline?.invalidate()
        deadline = timer(5) { $0.complete(close: true) }
    }

    private func openMicrophone() {
        guard let command = try? codec.micOpenCommand(), begin() else { return }
        capture = .opening
        stream = 0
        codec.applyAudioSync(codec: .adpcm16k, sequence: 0, predictor: 0, stepIndex: 0)
        send(command)
        openTimeout = timer(3) { $0.openTimedOut() }
        deadline = timer(60) { $0.complete(close: true) }
        keepAlive = timer(10, repeats: true) { radio in
            if let command = try? radio.codec.keepAliveCommand(streamID: radio.stream) { radio.send(command) }
        }
    }

    func openTimedOut() {
        guard capture == .opening else { return }
        cancel()
        Diagnostics.log.warning("Remote did not send audio before startup timeout")
        micFailed("No audio from the remote. Try again.")
    }

    func cancel() {
        if active, let command = try? codec.micCloseCommand(streamID: stream) { send(command) }
        capture = .idle
        openedByKey = false
        testing = false
        awaitingVoiceRequest = false
        keyFallback?.invalidate()
        releaseFallback?.invalidate()
        openTimeout?.invalidate()
        deadline?.invalidate()
        keepAlive?.invalidate()
        pcm = []
    }

    private func complete(close: Bool) {
        guard active else { return }
        let audio = pcm
        if !close { capture = .idle }
        cancel()
        finish(audio)
    }
}
