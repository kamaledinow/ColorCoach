import SwiftUI
import PhotosUI
import CoreImage
import CoreImage.CIFilterBuiltins

// MARK: - Параметры правки

struct Adjustments: Equatable {
    var exposure: Float = 0     // EV, -2...2
    var shadows: Float = 0      // -1...1  (+ открыть тени)
    var highlights: Float = 0   // 0...1   (приглушить света)
    var contrast: Float = 1     // 0.6...1.6
    var saturation: Float = 1   // 0...2
    var vibrance: Float = 0     // -1...1
    var warmth: Float = 0       // -1...1  (+ теплее)
}

// MARK: - Статистика кадра

struct ImageStats {
    var luma: Float = 0.5          // средняя яркость 0...1
    var contrast: Float = 0.2      // разброс яркости (стандартное отклонение)
    var saturation: Float = 0.3    // средняя насыщенность 0...1
    var warmth: Float = 0          // mean(R) - mean(B)
    var hue: Float = 0             // доминирующий тон, градусы
    var hueShare: Float = 0        // доля доминирующего тона
    var clipped: Float = 0         // доля пересвеченных пикселей
    var crushed: Float = 0         // доля чёрных пикселей

    var hueName: String {
        switch hue {
        case 15..<45: return "оранжевый"
        case 45..<75: return "жёлтый"
        case 75..<165: return "зелёный"
        case 165..<200: return "бирюзовый"
        case 200..<255: return "синий"
        case 255..<290: return "фиолетовый"
        case 290..<345: return "пурпурный"
        default: return "красный"
        }
    }
    var hueColor: Color { Color(hue: Double(hue) / 360, saturation: 0.75, brightness: 0.9) }
    var temperatureLabel: String {
        warmth > 0.05 ? "Тёплый баланс" : (warmth < -0.05 ? "Холодный баланс" : "Нейтральный баланс")
    }
}

// MARK: - Движок: анализ + Core Image

enum Engine {
    static let context = CIContext()

    /// Уменьшает картинку и сдвигает её в (0, 0)
    static func downscaled(_ image: CIImage, maxSide: CGFloat) -> CIImage {
        let e = image.extent
        let s = min(1, maxSide / max(e.width, e.height))
        return image.transformed(by: CGAffineTransform(scaleX: s, y: s).translatedBy(x: -e.minX, y: -e.minY))
    }

    static func render(_ input: CIImage, _ a: Adjustments) -> UIImage? {
        let out = pipeline(input, a)
        guard let cg = context.createCGImage(out, from: input.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    static func pipeline(_ input: CIImage, _ a: Adjustments) -> CIImage {
        var img = input

        let exposure = CIFilter.exposureAdjust()
        exposure.inputImage = img
        exposure.ev = a.exposure
        img = exposure.outputImage ?? img

        // Тепло: смещаем баланс красного и синего каналов
        let k = CGFloat(a.warmth) * 0.18
        let warm = CIFilter.colorMatrix()
        warm.inputImage = img
        warm.rVector = CIVector(x: 1 + k, y: 0, z: 0, w: 0)
        warm.gVector = CIVector(x: 0, y: 1, z: 0, w: 0)
        warm.bVector = CIVector(x: 0, y: 0, z: 1 - k, w: 0)
        warm.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        warm.biasVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        img = warm.outputImage ?? img

        let hs = CIFilter.highlightShadowAdjust()
        hs.inputImage = img
        hs.shadowAmount = a.shadows
        hs.highlightAmount = 1 - a.highlights
        img = hs.outputImage ?? img

        let vibrance = CIFilter.vibrance()
        vibrance.inputImage = img
        vibrance.amount = a.vibrance
        img = vibrance.outputImage ?? img

        let controls = CIFilter.colorControls()
        controls.inputImage = img
        controls.saturation = a.saturation
        controls.contrast = a.contrast
        img = controls.outputImage ?? img

        return img
    }

    /// Считает статистику на уменьшенной копии (~96 px)
    static func analyze(_ image: CIImage) -> ImageStats {
        let small = downscaled(image, maxSide: 96)
        let w = Int(small.extent.width.rounded()), h = Int(small.extent.height.rounded())
        guard w > 0, h > 0 else { return ImageStats() }

        var px = [UInt8](repeating: 0, count: w * h * 4)
        context.render(small, toBitmap: &px, rowBytes: w * 4,
                       bounds: CGRect(x: 0, y: 0, width: w, height: h),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))

        var sumL: Float = 0, sumL2: Float = 0, sumS: Float = 0, sumR: Float = 0, sumB: Float = 0
        var hot: Float = 0, dark: Float = 0
        var bins = [Float](repeating: 0, count: 12)   // 12 секторов по 30°, красный в центре нулевого

        for i in stride(from: 0, to: px.count, by: 4) {
            let r = Float(px[i]) / 255, g = Float(px[i + 1]) / 255, b = Float(px[i + 2]) / 255
            let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
            let (hue, sat, val) = hsv(r, g, b)
            sumL += l; sumL2 += l * l; sumS += sat; sumR += r; sumB += b
            if l > 0.97 { hot += 1 }
            if l < 0.02 { dark += 1 }
            let shifted = (hue + 15).truncatingRemainder(dividingBy: 360)
            bins[min(11, Int(shifted / 30))] += sat * val
        }

        let n = Float(w * h)
        let meanL = sumL / n
        let total = bins.reduce(0, +)
        let idx = bins.indices.max(by: { bins[$0] < bins[$1] }) ?? 0

        return ImageStats(
            luma: meanL,
            contrast: (max(0, sumL2 / n - meanL * meanL)).squareRoot(),
            saturation: sumS / n,
            warmth: sumR / n - sumB / n,
            hue: Float(idx) * 30,
            hueShare: total > 0 ? bins[idx] / total : 0,
            clipped: hot / n,
            crushed: dark / n
        )
    }

    private static func hsv(_ r: Float, _ g: Float, _ b: Float) -> (Float, Float, Float) {
        let mx = max(r, g, b), mn = min(r, g, b), d = mx - mn
        var h: Float = 0
        if d > 0 {
            if mx == r { h = (g - b) / d; if h < 0 { h += 6 } }
            else if mx == g { h = (b - r) / d + 2 }
            else { h = (r - g) / d + 4 }
            h *= 60
        }
        return (h, mx == 0 ? 0 : d / mx, mx)
    }
}

// MARK: - Правила: статистика -> подсказки

struct Tip: Identifiable {
    let id = UUID()
    let title: String
    let rule: String
    let apply: (inout Adjustments) -> Void
}

private func pct(_ v: Float) -> String { "\(Int((v * 100).rounded()))%" }

enum Rules {
    static func tips(for s: ImageStats) -> [Tip] {
        var t: [Tip] = []
        let neutral = s.saturation < 0.08

        // Свет
        if s.luma < 0.28 {
            t.append(Tip(
                title: "Приподними тени, а не всю экспозицию",
                rule: "Кадр тёмный (средняя яркость \(pct(s.luma))). Если поднять экспозицию целиком, вместе с тенями вспыхнут и самые яркие места. Надёжнее открыть тени и добавить совсем чуть-чуть света, тогда ночное настроение сохранится.",
                apply: { $0.shadows = 0.5; $0.exposure = 0.3 }))
        } else if s.luma > 0.7 {
            t.append(Tip(
                title: "Чуть убавь экспозицию",
                rule: "Кадр светлый (\(pct(s.luma))). Когда средний тон уезжает вверх, света сливаются, а цвета выцветают. Небольшая просадка экспозиции возвращает насыщенность без правки цвета.",
                apply: { $0.exposure = -0.4; $0.highlights = max($0.highlights, 0.3) }))
        }

        if s.clipped > 0.02 {
            t.append(Tip(
                title: "Верни детали в светах",
                rule: "Пересвечено \(pct(s.clipped)) кадра: там уже нет информации. Если это источник света (молния, фонарь), не перегибай: он и должен быть самым ярким местом, но форма (ветвление разряда) читается, только когда в светах остаётся запас.",
                apply: { $0.highlights = max($0.highlights, 0.6) }))
        }

        // Контраст
        if s.contrast < 0.15 {
            t.append(Tip(
                title: "Добавь контраст",
                rule: "Яркости в кадре сгруппированы в узком диапазоне, картинка выглядит плоской. Внимание зрителя держится там, где самый большой перепад светлого и тёмного, поэтому такому кадру нужен чуть больший размах.",
                apply: { $0.contrast = 1.15 }))
        } else if s.contrast > 0.3 {
            t.append(Tip(
                title: "Смягчи контраст",
                rule: "Перепад яркостей очень резкий: тени и света тянут внимание на себя, а середина тонов теряется. Лёгкое снижение контраста вернёт полутона.",
                apply: { $0.contrast = 0.9 }))
        }

        // Насыщенность
        if s.saturation > 0.55 {
            t.append(Tip(
                title: "Сними часть насыщенности",
                rule: "Правило 60-30-10: около 60% кадра занимает спокойная база, 30% вторичный цвет, 10% акцент. Когда насыщено всё сразу, акцента не остаётся, и глаз устаёт.",
                apply: { $0.saturation = 0.85 }))
        } else if s.saturation < 0.2 && !neutral {
            t.append(Tip(
                title: "Подними вибрацию, не насыщенность",
                rule: "Цвета в кадре приглушённые. Vibrance усиливает бледные цвета и почти не трогает уже яркие, поэтому небо и кожа не «горят», как при обычном повышении насыщенности.",
                apply: { $0.vibrance = 0.5 }))
        }

        // Цветовая температура и комплементарные пары
        if !neutral && s.warmth < -0.05 && (180..<270).contains(s.hue) && s.hueShare > 0.3 {
            t.append(Tip(
                title: "Добавь тёплый акцент к холодной гамме",
                rule: "Кадр построен на \(s.hueName) цвете. Синий и оранжевый стоят напротив друг друга на цветовом круге (комплементарная пара) и усиливают друг друга. Щепотка тепла даёт глазу точку опоры и глубину, на этом держатся кино-грейды teal & orange.",
                apply: { $0.warmth = 0.25 }))
        } else if !neutral && s.warmth > 0.12 {
            t.append(Tip(
                title: "Добавь немного прохлады",
                rule: "Когда весь кадр тёплый, он быстро становится «душным». В хорошей палитре есть и тёплые, и холодные зоны, так они уравновешивают друг друга.",
                apply: { $0.warmth = -0.2 }))
        }

        return t
    }
}

// MARK: - UI

struct ContentView: View {
    @State private var pickerItem: PhotosPickerItem?
    @State private var referencePickerItem: PhotosPickerItem?
    @State private var referenceImage: UIImage?
    @State private var referenceStats: ImageStats?
    @State private var source: CIImage?
    @State private var original: UIImage?
    @State private var preview: UIImage?
    @State private var stats: ImageStats?
    @State private var tips: [Tip] = []
    @State private var adj = Adjustments()
    @State private var showOriginal = false

    var body: some View {
        NavigationStack {
            Group {
                if let stats, let shown = showOriginal ? original : preview {
                    VStack(spacing: 0) {
                        Image(uiImage: shown)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 340)
                            .background(Color.black)
                            .overlay(alignment: .topLeading) {
                                if showOriginal {
                                    Text("Оригинал")
                                        .font(.caption.bold())
                                        .padding(6)
                                        .background(.ultraThinMaterial, in: Capsule())
                                        .padding(8)
                                }
                            }
                            .onLongPressGesture(minimumDuration: .infinity, pressing: { showOriginal = $0 }, perform: {})
                        ScrollView { panel(stats).padding() }
                    }
                } else {
                    ContentUnavailableView("Выбери фото", systemImage: "photo",
                                           description: Text("Приложение разберёт кадр и подскажет, что поправить, а ты решишь, принимать ли совет."))
                }
            }
            .navigationTitle("Color Coach")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        Image(systemName: "photo.on.rectangle")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    PhotosPicker(selection: $referencePickerItem, matching: .images) {
                        Image(systemName: "star.square.on.square")
                    }
                    .accessibilityLabel("Добавить фото-референс")
                }
            }
            .onChange(of: referencePickerItem) { _, item in
                guard let item else { return }
                Task { await loadReference(item) }
            }
            .onChange(of: pickerItem) { _, item in
                guard let item else { return }
                Task { await load(item) }
            }
            .task(id: adj) {
                guard let src = source else { return }
                preview = Engine.render(src, adj)
            }
        }
    }

    // MARK: Панель под фото

    @ViewBuilder
    private func panel(_ s: ImageStats) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Твой план обработки").font(.title3.bold())
                        Text(referenceImage == nil ? "Разберём кадр по шагам и объясним каждую правку." : "Референс поможет выбрать настроение и цвет.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if referenceImage != nil {
                        Button(role: .destructive) {
                            referenceImage = nil
                            referenceStats = nil
                            referencePickerItem = nil
                        } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("Удалить референс")
                    }
                }
                if let referenceImage, let referenceStats = referenceStats ?? stats {
                    HStack(spacing: 12) {
                        Image(uiImage: referenceImage)
                            .resizable().scaledToFill()
                            .frame(width: 76, height: 76).clipShape(RoundedRectangle(cornerRadius: 12))
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Референс").font(.headline)
                            Text("\(referenceStats.temperatureLabel) · насыщенность \(pct(referenceStats.saturation))")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("Перенести цветовое настроение") {
                                applyReference(referenceStats, to: s)
                            }
                            .font(.subheadline.weight(.semibold))
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
                } else {
                    PhotosPicker(selection: $referencePickerItem, matching: .images) {
                        Label("Добавить референс", systemImage: "plus")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    Chip(text: "Яркость \(pct(s.luma))")
                    Chip(text: "Насыщенность \(pct(s.saturation))")
                    Chip(text: s.temperatureLabel)
                    if s.saturation >= 0.08 {
                        Chip(text: "Доминирует: \(s.hueName)", swatch: s.hueColor)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Шаги").font(.title3.bold())
                    Spacer()
                    if tips.count > 1 {
                        Button("Применить всё") {
                            withAnimation { for t in tips { t.apply(&adj) } }
                        }
                    }
                }
                if tips.isEmpty {
                    Text("По базовым правилам кадр уже сбалансирован. Параметры ниже можно крутить на вкус.")
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(tips.enumerated()), id: \.element.id) { index, tip in
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Шаг \(index + 1)", systemImage: "(index + 1).circle.fill")
                            .font(.caption.weight(.semibold)).foregroundStyle(.tint)
                        Text(tip.title).font(.headline)
                        Text(tip.rule).font(.subheadline).foregroundStyle(.secondary)
                        Button("Применить") { withAnimation { tip.apply(&adj) } }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Параметры").font(.title3.bold())
                    Spacer()
                    Button("Сбросить", role: .destructive) { withAnimation { adj = Adjustments() } }
                }
                ParamSlider(title: "Экспозиция", value: $adj.exposure, range: -2...2)
                ParamSlider(title: "Тени", value: $adj.shadows, range: -1...1)
                ParamSlider(title: "Приглушить света", value: $adj.highlights, range: 0...1)
                ParamSlider(title: "Контраст", value: $adj.contrast, range: 0.6...1.6)
                ParamSlider(title: "Насыщенность", value: $adj.saturation, range: 0...2)
                ParamSlider(title: "Вибрация", value: $adj.vibrance, range: -1...1)
                ParamSlider(title: "Тепло", value: $adj.warmth, range: -1...1)
            }

            Text("Удерживай фото, чтобы увидеть оригинал.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Загрузка

    private func loadReference(_ item: PhotosPickerItem) async {
        guard let data = try? await item.loadTransferable(type: Data.self),
              let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return }
        let small = Engine.downscaled(image, maxSide: 1280)
        guard let rendered = Engine.render(small, Adjustments()) else { return }
        referenceImage = rendered
        referenceStats = Engine.analyze(small)
    }

    private func applyReference(_ reference: ImageStats, to current: ImageStats) {
        withAnimation {
            adj.exposure = max(-2, min(2, adj.exposure + (reference.luma - current.luma) * 1.5))
            adj.saturation = max(0, min(2, adj.saturation + (reference.saturation - current.saturation) * 0.7))
            adj.warmth = max(-1, min(1, adj.warmth + (reference.warmth - current.warmth) * 1.5))
        }
    }

    private func load(_ item: PhotosPickerItem) async {
        guard let data = try? await item.loadTransferable(type: Data.self),
              let full = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return }
        let src = Engine.downscaled(full, maxSide: 1280)
        let st = Engine.analyze(src)
        let base = Engine.render(src, Adjustments())
        source = src
        stats = st
        tips = Rules.tips(for: st)
        original = base
        preview = base
        adj = Adjustments()
    }
}

// MARK: - Мелкие вью

struct ParamSlider: View {
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: "%.2f", value))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range)
        }
    }
}

struct Chip: View {
    let text: String
    var swatch: Color? = nil

    var body: some View {
        HStack(spacing: 6) {
            if let swatch { Circle().fill(swatch).frame(width: 12, height: 12) }
            Text(text).font(.footnote.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.thinMaterial, in: Capsule())
    }
}

#Preview { ContentView() }
