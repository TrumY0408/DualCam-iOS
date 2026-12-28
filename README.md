# DualCam — quay và chụp đồng thời cam trước + cam sau (iPhone)

App iOS viết bằng Swift/SwiftUI cho iPhone 16 Pro Max (chạy được trên mọi iPhone hỗ trợ 2 camera cùng lúc: iPhone XS/XR trở lên, iOS 17+).

## Tính năng

| Tính năng | Cách làm |
|---|---|
| Quay/chụp **đồng thời cam sau + cam trước** | `AVCaptureMultiCamSession`, **Full HD 1080p 60 fps** (chạm số FPS ở thanh trên để đổi 30/60). Nếu phần cứng không kham nổi thì tự hạ: 60/30 → 30 → 720p. Máy nóng: tự hạ 30 rồi 24 fps, **không hạ độ nét**. Camera ở khung lớn luôn đọc đủ chi tiết cảm biến; nếu máy kham được, camera sau lấy hình lớn hơn (tới 4K) rồi thu về Full HD cho nét, kèm tăng nét nhẹ; chỉ camera ở ô nhỏ mới chạy chế độ gộp điểm ảnh cho mát. Bật/tắt bằng **QUAY KÉP** |
| 2 kiểu ghép | **Ô nhỏ** 3:4 ở góc trên phải (kéo tới sát mọi mép khung, kể cả ra sau các nút, miễn còn lộ một phần để kéo lại; mở lại app vẫn ở chỗ cũ; chạm để đổi camera chính) và **Chia đôi** trên/dưới. Camera trước ở ô nhỏ hoặc chia đôi lấy khung 4:3 đủ góc cảm biến (rộng hơn khung 16:9 khoảng 1,33 lần mỗi chiều) |
| **Quay 4K 60** | Chạm `FHD` ở thanh trên (hoặc nút **4K 60** trong bảng): phiên riêng chỉ dùng camera sau, vì iOS chỉ cho 4K tới 30 fps khi chạy cùng camera trước. Zoom 0,5× → 5× liền mạch cả trong lúc quay, HEVC ~55 Mbps (khoảng 400 MB mỗi phút). Bộ lọc (và làm đẹp sau khi quay) được dựng đủ 2160×3840; không bật bộ lọc thì ghi thẳng khung gốc của camera |
| Quay video | Tạm dừng / tiếp tục (video vẫn liền một file), chụp ảnh nhanh khi đang quay, đồng hồ đỏ 00:00:00 |
| **Làm mịn da** | Chỉ làm mịn vùng da mặt, giữ nét mắt, lông mày, môi; có "giữ cạnh" nên viền mũi, tóc, kính không bị nhoè. Thanh trượt 0–100. Chỉ làm đẹp **khuôn mặt to nhất**; hiện cả hai camera thì chỉ cam trước, hiện một camera thì camera đó. Ảnh làm đẹp ngay lúc chụp (mặc định bật cho cam trước; cam sau để nguyên cho nét) |
| **Làm đẹp video sau khi quay** | Lúc quay app không làm đẹp, để máy nhẹ và không khựng hình. Quay xong mở video trong màn xem lại, bấm **Làm đẹp**: chỉnh trên một khung xem thử, bấm Lưu thì app dựng lại từng khung thành video mới (đủ độ phân giải, tiếng giữ nguyên, video gốc còn nguyên). Quay kép thì tự biết ô camera trước nằm ở đâu, kể cả khi bị kéo đi giữa chừng. Phải giữ app mở tới khi xong. Kiểu làm đẹp này **tự nhiên** hơn kiểu của ảnh: chỉ mờ mụn và chỗ da không đều, giữ vân da; chỉ đụng chỗ có màu da (đo trên chính khuôn mặt) nên tóc, râu, kính, nền giữ nguyên; cổ và tai sáng theo mặt; mặt vừa hiện ra hay mất dấu thì đổi dần |
| **Làm sáng da** | Làm sáng riêng vùng mặt. Thanh trượt 0–100 |
| **Thon mặt, to mắt, trắng răng** | Bóp nhẹ vùng hàm/má, phóng nhẹ quanh mắt, làm trắng phần sáng trong miệng khi miệng mở. Mỗi camera nhớ một mức riêng; bảng LÀM ĐẸP chỉnh camera đang được làm đẹp |
| **Ống kính thật** | Quay kép: từ **1×** trở lên dùng thẳng ống kính chính (nét và mát nhất); dưới 1× thì mở camera có ống góc siêu rộng, từ 5× thì mở cặp ống chính + tele nếu máy cho chạy cùng cam trước, không thì zoom số (đổi ống làm hình khựng khoảng nửa giây; đang quay thì giữ nguyên ống). Zoom tối đa 25× khi chụp, 15× khi quay |
| **Lấy nét theo khuôn mặt** | Cả hai camera tự lấy nét và chỉnh sáng vào khuôn mặt lớn nhất (khỏi tối mặt khi ngược sáng). Chạm tay để lấy nét chỗ khác thì ưu tiên chỗ chạm 4 giây. Bật/tắt: **NÉT THEO MẶT** |
| **Xem lại trong app** | Chạm ảnh nhỏ góc dưới: ảnh/video xếp dạng ô 3 cột, chạm một ô để mở lớn rồi vuốt qua lại, phát video, **cắt** đầu/đuôi (lưu thành video mới, không giảm chất lượng), **làm đẹp** ảnh và video, chia sẻ, xoá (khỏi DualCam hoặc cả Thư viện Ảnh). **Giữ một ô** để tích chọn nhiều mục rồi chia sẻ hoặc xoá cùng lúc |
| **Lấy từ Thư viện** | Trong màn xem lại bấm **Thêm**, chọn tới 10 ảnh hoặc video có sẵn trong iPhone (kể cả trên iCloud) để làm đẹp hoặc cắt. Dùng khung chọn của iOS nên app không cần quyền xem Thư viện; bản gốc không bị sửa, không bị xoá. Ảnh làm đẹp ra đủ điểm ảnh, giữ giờ chụp, nơi chụp và phần sáng HDR; video HDR giữ đủ 10 bit |
| **Nhận diện khuôn mặt siêu nhạy** | Vision revision 3 (bắt được mặt nhỏ, nghiêng, xoay) chạy liên tục trên **cả 2 camera** (khoảng 15 lần/giây; 30 lần/giây ở khung lớn khi đang làm đẹp ảnh), ngưỡng tin cậy thấp, bám theo từng khuôn mặt và làm mượt (di chuyển nhanh thì bám ngay, đứng yên thì không rung), giữ khung thêm vài frame khi mất dấu để không nhấp nháy |
| Bộ lọc màu | Gốc, Tươi, Ấm, Lạnh, Đen trắng, Hoài cổ |
| Xem trước = kết quả | Màn hình hiển thị đúng khung sẽ lưu (khung vàng quanh mặt chỉ hiện trên màn hình, không ghi vào ảnh/video) |
| **Ảnh như app Camera** | Chế độ ẢNH mặc định chỉ dùng **3 camera sau** (0,5× / 1× / 5×), khung **4:3**, mức xử lý cao nhất của iOS. 24 MP ở ống chính (iOS xử lý nốt trong app Ảnh, như app Camera), 12 MP ở 2×, 5× và góc rộng; chạm vào số MP để chọn **48 MP** khi không phóng to. File được lưu nguyên như iOS chụp ra; bật làm đẹp camera sau hoặc bộ lọc thì ảnh vẫn đủ 24 / 48 MP (app chụp 48 MP, sửa rồi thu về cỡ đã chọn). Nút **CAM TRƯỚC** trong bảng: chụp cùng lúc cả camera trước, khi đó ảnh nhỏ hơn và được ghép lại đúng cỡ ảnh của camera chính. Lưu HEIC, màu P3, kèm phần sáng HDR (iOS 18) và thông tin chụp. Đèn flash tự động / bật / tắt. Cầm ngang thì ảnh ra ngang |
| Lưu | Ảnh HEIC (chụp lúc đang quay: JPEG) và video HEVC 1080×1920 60 fps (~20 Mbps) hoặc 4K 60 fps (~55 Mbps) có tiếng, lưu thẳng vào app Ảnh |
| Tối ưu iPhone 16 Pro Max | Camera xuất YUV 4:2:0 (nhẹ hơn BGRA), mỗi khung chỉ dựng **một lần** trên GPU rồi dùng chung cho màn hình, video và ảnh; bộ mã hoá HEVC phần cứng; **nút Camera Control** và nút âm lượng dùng làm nút chụp/quay; trượt nhẹ Camera Control để zoom (iOS 18) |
| Khác | Chạm để lấy nét + đo sáng, hẹn giờ 3s/10s, zoom cam sau bằng nút, **vòng xoay** như app Camera hoặc chụm hai ngón, đèn, bù phơi sáng ±2 EV, lưới 3×3, lật cam trước như gương, đếm số khuôn mặt |

## Cấu trúc mã

```
project.yml                 cấu hình dự án (XcodeGen tạo ra DualCam.xcodeproj)
.github/workflows/          build trên máy Mac của GitHub, xuất file IPA
DualCam/
  DualCamApp.swift          điểm khởi động app
  ContentView.swift         giao diện (tiếng Việt)
  ZoomControl.swift         hàng nút zoom và vòng xoay zoom
  CameraModel.swift         trạng thái giao diện, nút chụp/quay
  MultiCamCapture.swift     mở cam sau + cam trước + micro cùng lúc
  FrameProcessor.swift      xử lý từng khung: nhận diện mặt → làm mịn → lọc màu → ghép
  FaceDetector.swift        nhận diện + bám theo khuôn mặt
  BeautyFilter.swift        làm mịn/làm sáng da, bộ lọc màu, khung khuôn mặt
  FrameCompositor.swift     ghép 2 camera (PiP / chia đôi)
  RearPhotoCamera.swift     chụp ảnh bằng 3 camera sau, 24 / 48 MP
  RearVideoCamera.swift     quay 4K 60 bằng riêng camera sau
  PhotoComposer.swift       ghép ảnh chụp đủ điểm ảnh, ghi HEIC
  MovieRecorder.swift       ghi video + âm thanh
  MovieRewriter.swift       dựng lại từng khung của phim đã quay, tiếng chép nguyên
  VideoBeauty.swift         làm đẹp video sau khi quay
  PhotoBeauty.swift         làm đẹp ảnh có sẵn, đủ điểm ảnh
  LibraryImport.swift       lấy ảnh, video từ Thư viện vào app
  BeautifyView.swift        màn "Làm đẹp ảnh" / "Làm đẹp video"
  PhotoLibrary.swift        lưu vào app Ảnh
  PreviewView.swift         hiển thị khung đã ghép (AVSampleBufferDisplayLayer) + khung khuôn mặt
  CameraButton.swift        các mục chỉnh trên nút Camera Control
  OpenCameraIntent.swift    lệnh "mở DualCam" dùng chung cho app và hai phần mở rộng
DualCamCapture/             chạy khi bấm nút Camera Control lúc máy đang khoá
DualCamControls/            nút "Mở DualCam" cho Trung tâm điều khiển, màn hình khoá
```

## Cài lên iPhone

App iPhone chỉ build được bằng Xcode trên macOS. Có 2 cách:

### Cách 1 — Không có Mac (dùng máy Windows hiện tại)

1. Tạo tài khoản GitHub (miễn phí), tạo một repository **riêng tư** và đẩy toàn bộ thư mục này lên nhánh `main`.
2. GitHub sẽ tự build trên máy Mac của họ (tab **Actions** → "Build iOS IPA", khoảng 5–10 phút).
   Repo riêng tư có 2.000 phút miễn phí/tháng, nhưng phút macOS tính gấp 10 lần, nên dùng được khoảng 20 lần build mỗi tháng.
3. Mở lần chạy vừa xong → mục **Artifacts** → tải `DualCam-unsigned-ipa` (file zip chứa `DualCam-unsigned.ipa`).
4. Trên Windows cần **iTunes** bản tải từ trang Apple (Impactor dùng driver của iTunes để nói chuyện với iPhone) và **Impactor** —
   công cụ cài app mã nguồn mở (MIT): https://github.com/CLARATION/Impactor/releases (tải `Impactor-windows-x86_64-portable.exe`,
   chạy ngay không cần cài). File không có chữ ký số; nên đối chiếu mã SHA256 với số GitHub ghi ở trang phát hành trước khi chạy.
5. Cắm iPhone vào máy tính bằng cáp, mở khoá iPhone, bấm **Tin cậy máy tính này** nếu được hỏi.
6. Mở Impactor → đăng nhập Apple ID (nên dùng Apple ID phụ) → nhập mã xác minh gửi về iPhone →
   chọn file `DualCam-unsigned.ipa` → cài. Impactor tự ký app bằng Apple ID đó.
7. Trên iPhone:
   - **Cài đặt → Cài đặt chung → VPN & Quản lý thiết bị** → chọn Apple ID của bạn → **Tin cậy**.
   - **Cài đặt → Quyền riêng tư & Bảo mật → Chế độ nhà phát triển** → bật, khởi động lại máy, xác nhận **Bật**.
8. Mở DualCam, cho phép Camera, Micro, Ảnh.

> Với Apple ID miễn phí, app chạy được **7 ngày**, sau đó cài lại bằng Impactor (dữ liệu không mất).
> Apple ID miễn phí cài được tối đa 3 app tự ký cùng lúc.
> Tài khoản Apple Developer (99 USD/năm) cho chạy 1 năm và cài qua TestFlight.

### Cách 2 — Có máy Mac

```bash
brew install xcodegen
cd "App camera"
xcodegen generate
open DualCam.xcodeproj
```

Trong Xcode: chọn target **DualCam** → **Signing & Capabilities** → chọn Team (Apple ID của bạn); nếu báo trùng thì đổi Bundle Identifier (ví dụ `vn.tenban.dualcam`). Cắm iPhone, chọn iPhone làm đích rồi bấm ▶︎.

## Cách dùng

Bố cục giống app Camera của iPhone:

- **Thanh trên, bên trái**: bật/tắt khung khuôn mặt · `FHD · 60 FPS` (chạm `FHD` để đổi sang 4K, chạm số FPS để đổi 30/60; không đổi được khi đang quay) · số khuôn mặt (ô vàng).
- **Thanh trên, bên phải**: ⚡ đèn (ở chế độ ẢNH là đèn flash: tự động → bật → tắt) · **nút 9 chấm** mở bảng điều khiển chứa mọi công cụ:
  - LÀM ĐẸP (mịn da, sáng da, thon mặt, to mắt, trắng răng — riêng từng camera; chỉ cho ảnh, video làm đẹp ở màn xem lại) · BỘ LỌC · HẸN GIỜ (tắt → 3s → 10s) · **QUAY KÉP** · **4K 60** · Ô NHỎ/CHIA ĐÔI
  - ĐÈN · PHƠI SÁNG · 60 FPS · KHUÔN MẶT · LƯỚI · GƯƠNG · NÉT THEO MẶT
  - **Tự đo máy** (cuối bảng): tự quay thử ~2 phút rưỡi để đo số hình/giây, lúc đứng hình lâu nhất và độ nóng, video thử bị xoá ngay, đo xong camera tự tắt. **Đo kiểu concert** (~3 phút rưỡi) thay hình camera bằng cảnh giả: tối, đèn chớp, tới 25 khuôn mặt, máy bận
  - Trong LÀM ĐẸP và BỘ LỌC, chạm `‹` để quay lại bảng. Chạm nút 9 chấm hoặc khung hình để đóng.
- **Chạm vào khung hình** để lấy nét và đo sáng chỗ đó (ô vuông vàng).
- **Hàng zoom** `0,5 · 1 · 2 · 5` phía trên nút quay (máy không có góc siêu rộng/tele: `1 · 2 · 3 · 5`): chạm để nhảy tới mốc; **giữ nhẹ một con số** để vòng xoay hiện ra rồi vuốt trái/phải để chỉnh chính xác (kéo ngang luôn cũng được); một lần vuốt 70% bề ngang màn hình là đi hết từ 0,5x tới 15x, nhấc tay ở đâu đứng ở đó rồi vòng tự đóng. Chụm/mở hai ngón cũng zoom được.
- **Nút tròn lớn**, **nút Camera Control** hoặc **nút âm lượng**: đỏ = quay video, trắng = chụp ảnh. Đang đếm ngược hẹn giờ thì bấm lần nữa để huỷ.
- **Nút Camera Control** (iPhone 16, iOS 18):
  - Bấm để mở DualCam: chọn một lần trong Cài đặt › Camera › Điều khiển camera. Máy đang khoá thì mở khoá bằng Face ID rồi vào thẳng app.
  - Trong app: bấm = chụp/quay; ở chế độ ẢNH, giữ = quay, thả = dừng. Bấm nhẹ rồi vuốt để chỉnh; bấm nhẹ hai lần để đổi mục: zoom, ống kính, phơi sáng, khung lớn, mịn da (chỉ ở chế độ ẢNH), bộ lọc, chế độ (iOS giới hạn số mục, thừa thì bỏ từ cuối).
  - Có thêm nút "Mở DualCam" cho Trung tâm điều khiển, màn hình khoá và nút Tác vụ.
- **Khi đang quay**: đồng hồ đỏ góc trên trái · nút ⏸ tạm dừng (bên trái) · nút ■ dừng (giữa) · nút trắng chụp nhanh (bên phải).
- **Thanh dưới**: ảnh vừa chụp (chạm để xem lại, cắt, làm đẹp, chia sẻ, xoá) · `VIDEO | ẢNH` · đổi camera.
- **Ô nhỏ**: kéo để di chuyển, chạm để đổi camera chính.

## Giới hạn hiện tại

- Ảnh 24/48 MP chỉ có khi chụp riêng camera sau; bật CAM TRƯỚC thì iOS giới hạn cỡ ảnh. Ảnh có làm đẹp hoặc bộ lọc vẫn đủ điểm ảnh nhưng không còn phần sáng HDR. Bản 24 MP hoàn chỉnh nằm trong app Ảnh, bản xem lại trong DualCam là bản tạm. Chưa có chế độ Ban đêm (iOS không mở cho app ngoài). Ảnh chụp trong lúc quay video vẫn lấy từ khung video (1080×1920, hoặc 2160×3840 khi quay 4K).
- 4K 60 chỉ có camera sau; bật QUAY KÉP hoặc đổi sang camera trước thì về Full HD. Máy nóng và tốn pin hơn Full HD, nhất là khi bật bộ lọc.
- App khoá màn hình dọc.
- Ống 0,5× và 5× thật chỉ có khi máy chạy được camera nhiều ống kính cùng cam trước; nếu không, app dùng ống chính và zoom số.
- Quay dài: khi iPhone còn dưới ~500 MB, app tự dừng và lưu video. App bị tắt giữa chừng thì lần mở sau tự khôi phục phần đã quay.
