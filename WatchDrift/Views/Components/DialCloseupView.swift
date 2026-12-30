import SwiftUI

/// 带金属拉丝表圈质感的表盘特写镜头组件
struct DialCloseupView: View {
    let filename: String?
    var directImage: UIImage? = nil
    var size: CGFloat = 88
    var isCircular: Bool = true

    var body: some View {
        let resolvedImage = directImage ?? PhotoStorageService.shared.loadImage(filename: filename)

        ZStack {
            if let uiImage = resolvedImage {
                if isCircular {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size, height: size)
                        .clipShape(Circle())
                } else {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size, height: size)
                        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                }
            } else {
                placeholderDial
            }
        }
        .frame(width: size, height: size)
        .overlay {
            bezelStrokeOverlay
        }
        .shadow(color: .black.opacity(0.45), radius: 8, x: 0, y: 4)
    }

    @ViewBuilder
    private var placeholderDial: some View {
        let fillGradient = RadialGradient(
            colors: [
                Color(red: 0.18, green: 0.20, blue: 0.26),
                Color(red: 0.08, green: 0.09, blue: 0.12)
            ],
            center: .center,
            startRadius: 4,
            endRadius: size * 0.6
        )

        if isCircular {
            Circle()
                .fill(fillGradient)
                .overlay {
                    Image(systemName: "clock.circle.fill")
                        .font(.system(size: size * 0.42, weight: .light))
                        .foregroundStyle(HorologyTheme.champagneGold.opacity(0.75))
                }
        } else {
            RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                .fill(fillGradient)
                .overlay {
                    Image(systemName: "clock.circle.fill")
                        .font(.system(size: size * 0.42, weight: .light))
                        .foregroundStyle(HorologyTheme.champagneGold.opacity(0.75))
                }
        }
    }

    @ViewBuilder
    private var bezelStrokeOverlay: some View {
        let ringGradient = LinearGradient(
            colors: [
                HorologyTheme.champagneGold.opacity(0.75),
                Color.white.opacity(0.22),
                HorologyTheme.champagneGold.opacity(0.45)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        let strokeWidth: CGFloat = size >= 96 ? 2.5 : 1.8

        if isCircular {
            Circle()
                .strokeBorder(ringGradient, lineWidth: strokeWidth)
        } else {
            RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                .strokeBorder(ringGradient, lineWidth: strokeWidth)
        }
    }
}

/// 支持双指高倍缩放（1x~6x）与平移拖拽的表盘高清检视组件（用于读秒微调与历史原图查看）
struct ZoomableWatchPhotoView: View {
    let image: UIImage
    var showCrosshair: Bool = false

    @State private var currentScale: CGFloat = 1.0
    @State private var steadyScale: CGFloat = 1.0
    @State private var currentOffset: CGSize = .zero
    @State private var steadyOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            let totalScale = min(max(steadyScale * currentScale, 1.0), 6.0)
            let combinedOffset = CGSize(
                width: steadyOffset.width + currentOffset.width,
                height: steadyOffset.height + currentOffset.height
            )

            ZStack {
                Color.black

                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .scaleEffect(totalScale)
                    .offset(combinedOffset)
                    .gesture(
                        SimultaneousGesture(
                            MagnifyGesture()
                                .onChanged { value in
                                    currentScale = value.magnification
                                }
                                .onEnded { value in
                                    let next = min(max(steadyScale * value.magnification, 1.0), 6.0)
                                    steadyScale = next
                                    currentScale = 1.0
                                    if next <= 1.02 {
                                        withAnimation(.spring(response: 0.28)) {
                                            steadyScale = 1.0
                                            steadyOffset = .zero
                                        }
                                    }
                                },
                            DragGesture()
                                .onChanged { value in
                                    guard steadyScale * currentScale > 1.02 else { return }
                                    currentOffset = value.translation
                                }
                                .onEnded { value in
                                    guard steadyScale > 1.02 else {
                                        currentOffset = .zero
                                        return
                                    }
                                    let maxX = geo.size.width * (steadyScale - 1.0) * 0.5
                                    let maxY = geo.size.height * (steadyScale - 1.0) * 0.5
                                    let clampedX = min(max(steadyOffset.width + value.translation.width, -maxX), maxX)
                                    let clampedY = min(max(steadyOffset.height + value.translation.height, -maxY), maxY)
                                    steadyOffset = CGSize(width: clampedX, height: clampedY)
                                    currentOffset = .zero
                                }
                        )
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            if steadyScale > 1.5 {
                                steadyScale = 1.0
                                steadyOffset = .zero
                            } else {
                                steadyScale = 2.6
                            }
                        }
                    }

                if showCrosshair {
                    Circle()
                        .strokeBorder(HorologyTheme.champagneGold.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [5, 5]))
                        .frame(width: min(geo.size.width, geo.size.height) * 0.72)
                        .allowsHitTesting(false)
                }

                // 右下角缩放倍率与快速复位提示
                VStack {
                    Spacer()
                    HStack {
                        Text("双指或双击放大核对秒针")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.75))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())

                        Spacer()

                        Button {
                            withAnimation(.spring(response: 0.28)) {
                                if steadyScale < 2.2 {
                                    steadyScale = 2.5
                                } else {
                                    steadyScale = 1.0
                                    steadyOffset = .zero
                                }
                            }
                        } label: {
                            Label(
                                String(format: "%.1fx", totalScale),
                                systemImage: totalScale > 1.2 ? "arrow.down.right.and.arrow.up.left" : "plus.magnifyingglass"
                            )
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(HorologyTheme.champagneGold)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                        }
                    }
                    .padding(10)
                }
            }
            .clipped()
        }
    }
}
