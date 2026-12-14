import SwiftUI

private let tftSpeedPresets: [(speed: Int, key: KeyEquivalent)] = [(0, "0"), (60, "6"), (61, "7"), (100, "9")]

struct TFTDebugMenu: View {
    @ObservedObject var controls: TFTControls

    var body: some View {
        Menu {
            Button { controls.runDemo() } label: { Label("一键演示 · 100 km/h", systemImage: "play.fill") }
            Button { controls.reset() } label: { Label("停止演示并归零", systemImage: "arrow.counterclockwise") }
            Menu("手把按键") {
                ForEach(TFTKey.allCases, id: \.self) { key in
                    Button(key.rawValue) { controls.press(key) }
                }
            }
            Section("快捷车速") {
                ForEach(tftSpeedPresets, id: \.speed) { preset in
                    Button("\(preset.speed) km/h") { controls.setSpeed(preset.speed) }
                }
            }
            Section {
                option("左转向", .left)
                option("右转向", .right)
                option("刹车", .brake)
                option("充电动画", .charging)
                option("模拟播放", .music)
                option("模拟来电", .incoming)
            }
        } label: {
            Label("调试", systemImage: "slider.horizontal.3")
        }
        .menuOrder(.fixed)
        .accessibilityIdentifier("tft.debugMenu")
    }

    private func option(_ title: String, _ key: TFTProperty) -> some View {
        Toggle(title, isOn: Binding(get: { controls.isOn(key) }, set: { on in
            if controls.isOn(key) != on { controls.toggle(key) }
        }))
    }
}

struct TFTDebugPanel: View {
    enum Tab: String, CaseIterable {
        case keypad = "手把", drive = "行驶", lights = "状态", vehicle = "数据", phone = "手机"
    }

    @ObservedObject var controls: TFTControls
    @State private var tab = Tab.keypad
    @State private var clock = Date()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(controls: TFTControls, tab: Tab = .keypad) {
        self.controls = controls
        _tab = State(initialValue: tab)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Button {
                    if controls.demoTime == nil { controls.runDemo() } else { controls.reset() }
                } label: {
                    if let elapsed = controls.demoTime {
                        Label("停止演示  \(Int(elapsed)) / \(Int(TFTControls.duration)) s", systemImage: "stop.fill").monospacedDigit()
                    } else {
                        Label("一键演示", systemImage: "play.fill")
                    }
                }.buttonStyle(TFTButtonStyle(selected: true)).keyboardShortcut("d")
                Button { controls.reset() } label: {
                    Label("归零", systemImage: "arrow.counterclockwise")
                }.buttonStyle(TFTButtonStyle(selected: false)).frame(width: 96).keyboardShortcut(".")
            }
            if let warning = controls.warning {
                Text(warning).font(.footnote).foregroundStyle(.orange)
            }
            Picker("调试面板", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            Group {
                switch tab {
                case .keypad: keypad
                case .drive: drive
                case .lights: lights
                case .vehicle: vehicle
                case .phone: phone
                }
            }.transition(.opacity)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: tab)
        }
    }

    private var keypad: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                key(.back, "arrow.uturn.backward").keyboardShortcut(.escape, modifiers: [])
                key(.up, "chevron.up").keyboardShortcut(.upArrow, modifiers: [])
                key(.longBack)
            }
            HStack(spacing: 8) {
                key(.left, "chevron.left").keyboardShortcut(.leftArrow, modifiers: [])
                key(.confirm).keyboardShortcut(.return, modifiers: [])
                key(.right, "chevron.right").keyboardShortcut(.rightArrow, modifiers: [])
            }
            HStack(spacing: 8) {
                key(.custom)
                key(.down, "chevron.down").keyboardShortcut(.downArrow, modifiers: [])
                key(.auto)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func key(_ key: TFTKey, _ icon: String? = nil) -> some View {
        Button { controls.press(key) } label: {
            if let icon {
                if key == .back { Label(key.rawValue, systemImage: icon) }
                else { Image(systemName: icon).font(.body.weight(.semibold)) }
            } else { Text(key.rawValue) }
        }
        .buttonStyle(TFTButtonStyle(selected: key == .confirm))
        .accessibilityLabel(key.rawValue)
        .accessibilityIdentifier("tft.key.\(key.rawValue)")
    }

    private var drive: some View {
        VStack(spacing: 12) {
            slider(controls.targetSpeed == nil ? "车速" : "目标车速", controls.targetSpeed ?? controls.value(.speed),
                   0...1200, "km/h", scale: 0.1, digits: 1, controls.moveSpeedSlider)
            HStack(spacing: 6) {
                ForEach(tftSpeedPresets, id: \.speed) { preset in
                    Button("\(preset.speed)") { controls.setSpeed(preset.speed) }
                        .buttonStyle(TFTButtonStyle(selected: controls.value(.speed) == preset.speed * 10))
                        .keyboardShortcut(preset.key)
                }
            }
            let gears = TFTGear.allCases.filter(controls.available)
            let columns = gears.count <= 7 ? 4 : 5
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns), spacing: 6) {
                Button("P") { controls.select(nil) }.buttonStyle(TFTButtonStyle(selected: controls.isOn(.parked)))
                ForEach(gears, id: \.self) { gear in
                    Button(gear.label) { controls.select(gear) }
                        .buttonStyle(TFTButtonStyle(selected: !controls.isOn(.parked) && controls.value(.gear) == gear.rawValue))
                }
            }
            Toggle("车速跟随 · 自动计算功率", isOn: Binding(get: { controls.targetSpeed != nil }, set: controls.setFollowing))
                .font(.subheadline).tint(.teal)
            slider("功率", controls.value(.power) / 100, -30...120, "kW", scale: 0.1, digits: 1) {
                controls.setPower($0 * 100)
            }.disabled(controls.targetSpeed != nil)
            HStack(spacing: 8) {
                chip("刹车", .brake).keyboardShortcut("b")
                chip("能量回收", .recovery)
                chip("定速巡航", .cruise)
            }
            DisclosureGroup("档位与功率配置") {
                VStack(spacing: 12) {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                        ForEach(TFTGear.allCases.filter { $0 != .automatic }, id: \.self) { gear in
                            Button(gear.label) { controls.toggleGear(gear) }
                                .buttonStyle(TFTButtonStyle(selected: controls.available(gear)))
                                .accessibilityValue(controls.available(gear) ? "已启用" : "未启用")
                        }
                    }.disabled(controls.demoTime != nil)
                    dataSlider("驱动功率量程", .maxPower, 1...120, "kW", scale: 0.1, digits: 1, step: 100)
                    dataSlider("回收功率量程", .maxRecovery, 1...30, "kW", scale: 0.1, digits: 1, step: 100)
                }.padding(.top, 8)
            }.font(.subheadline)
        }
    }

    private var lights: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                chip("左转向", .left, "arrow.left").keyboardShortcut("l")
                chip("右转向", .right, "arrow.right").keyboardShortcut("r")
            }
            HStack(spacing: 8) { chip("近光", .lowBeam); chip("远光", .highBeam); chip("位置灯", .position) }
            HStack(spacing: 8) { chip("自动大灯", .autoLight); chip("TCS", .tcs); chip("READY", .ready) }
            HStack(spacing: 8) { chip("边撑", .stand); chip("有人就座", .seat); chip("刹车", .brake).keyboardShortcut("b") }
            HStack(spacing: 8) { chip("安全锁", .safetyLock); chip("龙头锁", .headLock) }
            HStack(spacing: 8) { chip("高温告警", .hot); chip("低温告警", .cold) }
            chip(controls.isOn(.charging) ? "停止充电" : "充电动画", .charging, "bolt.fill")
        }
    }

    private func chip(_ title: String, _ key: TFTProperty, _ icon: String? = nil) -> some View {
        Button { controls.toggle(key) } label: {
            if let icon { Label(title, systemImage: icon) } else { Text(title) }
        }
        .buttonStyle(TFTButtonStyle(selected: controls.isOn(key)))
        .accessibilityValue(controls.isOn(key) ? "已开启" : "已关闭")
    }

    private var vehicle: some View {
        VStack(spacing: 12) {
            dataSlider("电量", .battery, 0...100, "%")
            dataSlider("续航", .range, 0...5000, "km", scale: 0.1, digits: 1)
            HStack {
                Toggle("跟随本机时间", isOn: Binding(get: { controls.value(.clock) == Int(UInt32.max) }, set: { follow in
                    if follow { controls.setClock(minutes: nil) } else { pinClock(clock) }
                })).tint(.teal)
                if controls.value(.clock) != Int(UInt32.max) {
                    DatePicker("仪表时间", selection: $clock, displayedComponents: .hourAndMinute)
                        .labelsHidden().onChange(of: clock, perform: pinClock)
                }
            }.font(.subheadline)
            dataSlider("总里程", .odometer, 0...100_000, "km", step: 1000)
            dataSlider("本次里程", .trip, 0...5000, "km", scale: 0.1, digits: 1)
            dataSlider("气温", .temperature, -40...60, "℃", offset: 50)
            dataSlider("前轮胎压", .frontPressure, 0...250, "bar", scale: 0.02, digits: 2)
            dataSlider("后轮胎压", .rearPressure, 0...250, "bar", scale: 0.02, digits: 2)
            dataSlider("前轮胎温", .frontTemperature, -40...120, "℃", offset: 40)
            dataSlider("后轮胎温", .rearTemperature, -40...120, "℃", offset: 40)
        }
    }

    private func pinClock(_ date: Date) {
        let components = Calendar.current.dateComponents([.hour, .minute], from: date)
        if let hour = components.hour, let minute = components.minute { controls.setClock(minutes: hour * 60 + minute) }
    }

    private func dataSlider(_ title: String, _ key: TFTProperty, _ range: ClosedRange<Int>, _ unit: String,
                            scale: Double = 1, digits: Int = 0, step: Int = 1, offset: Int = 0) -> some View {
        slider(title, (controls.value(key) - offset) / step, range, unit, scale: scale, digits: digits) {
            controls.setData(key, $0 * step + offset)
        }
    }

    private func slider(_ title: String, _ value: Int, _ range: ClosedRange<Int>, _ unit: String,
                        scale: Double = 1, digits: Int = 0, _ change: @escaping (Int) -> Void) -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                Text("\((Double(value) * scale).formatted(.number.precision(.fractionLength(digits)))) \(unit)")
                    .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { Double(value) }, set: { change(Int($0.rounded())) }),
                   in: Double(range.lowerBound)...Double(range.upperBound), step: 1)
                .tint(.teal).accessibilityLabel(title)
                .accessibilityValue("\((Double(value) * scale).formatted(.number.precision(.fractionLength(digits)))) \(unit)")
        }
    }

    private var phone: some View {
        VStack(spacing: 12) {
            HStack {
                TextField("联系人", text: $controls.contact)
                TextField("号码", text: $controls.phone).keyboardType(.phonePad)
            }.disabled(controls.isOn(.incoming))
            chip(controls.isOn(.incoming) ? "挂断" : "模拟来电", .incoming, "phone.fill")
                .keyboardShortcut("i")
            HStack {
                TextField("歌曲", text: $controls.track)
                TextField("歌手", text: $controls.artist)
            }.disabled(controls.isOn(.music))
            chip(controls.isOn(.music) ? "暂停音乐" : "模拟播放", .music, "music.note")
                .keyboardShortcut("m", modifiers: [.command, .shift])
            Text("只向模拟仪表发送名称与状态，不会拨打电话或播放声音。")
                .font(.footnote).foregroundStyle(.secondary)
        }.textFieldStyle(.roundedBorder)
    }
}

private struct TFTButtonStyle: ButtonStyle {
    let selected: Bool
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
            .foregroundStyle(selected ? (colorScheme == .dark ? Color.black : .white) : .primary)
            .frame(maxWidth: .infinity, minHeight: 46)
            .background(selected ? Color.ninebotAccent : Color(uiColor: .secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
            .modifier(PressFeedback(pressed: configuration.isPressed))
    }
}
