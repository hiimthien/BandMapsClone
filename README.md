# BandMaps Clone — Dẫn đường Apple Maps cho iPhone 12 Pro + Xiaomi Smart Band 10

Dự án clone theo phong cách **Band Maps**, gồm 2 thành phần đồng bộ với nhau:
1. **Ứng dụng iOS Native (`ios/`)** — viết bằng **SwiftUI + Apple MapKit + CoreBluetooth**, tối ưu cho **iPhone 12 Pro (iOS 17+)**.
2. **Mini-app Xiaomi Vela (`vela-rpk/`)** — ứng dụng `.rpk` thiết kế đúng độ phân giải **212×520 AMOLED** của **Xiaomi Smart Band 10** (hiển thị mũi tên rẽ, bản đồ thu nhỏ heading-up, biển báo giới hạn tốc độ & rung cảnh báo).

---

## Tính năng chính

- **Apple MapKit miễn phí (không cần API key):** Tìm kiếm địa điểm tiếng Việt, gợi ý POI nhanh tại Việt Nam (*Trạm xăng, Quán ăn, Cà phê, Bãi giữ xe, Bệnh viện, ATM*), chọn tuyến đường thay thế, camera 3D tự xoay theo hướng di chuyển và tự động tính lại lộ trình khi đi lệch.
- **Biển báo giới hạn tốc độ & cảnh báo quá tốc độ:** Tự động tra cứu `maxspeed` từ OpenStreetMap Overpass API kết hợp bảng ước tính tốc độ đường Việt Nam (có thể chạm để đặt giới hạn thủ công). Khi vượt quá tốc độ, cả iPhone và Mi Band 10 đều đổi nền đỏ và rung cảnh báo.
- **Bản đồ thu nhỏ trực tiếp cho Mi Band 10 (212×520):** Chiếu tuyến đường Apple Maps theo chế độ hướng-đi-lên (*heading-up*) thành dữ liệu vector siêu nhẹ truyền qua Bluetooth, hỗ trợ **chế độ ngoài trời nắng (tương phản cao)**, nhãn **"Sau đó..."** cho khúc rẽ kế tiếp, thanh tiến độ hành trình và màn hình **xem trước Mi Band 10 trực tiếp ngay trên iPhone**.
- **Chỉ đường bằng giọng nói tiếng Việt (`AVSpeechSynthesizer`):** Tự động đọc hướng rẽ ở các mốc 300m / 100m / 30m, đọc cảnh báo quá tốc độ, tự hạ nhỏ nhạc nền và vẫn phát giọng nói khi khóa màn hình iPhone bỏ túi.
- **Nhận địa điểm từ Google Maps / Apple Maps & Lưu địa điểm quen thuộc:** Hỗ trợ dán trực tiếp link `maps.app.goo.gl`, Google Maps, Apple Maps hoặc tọa độ `lat, lng` (và nhận 1 chạm từ Bảng chia sẻ qua Phím tắt iOS `bandmaps://navigate?url=...`). Cho phép lưu **Nhà**, **Công ty**, địa điểm yêu thích và lịch sử gần đây.
- **2 chế độ kết nối Mi Band 10:**
  - **BLE trực tiếp + Vela `.rpk`:** Sử dụng `AuthKey` (32 ký tự hex) & `phone_id` theo giao thức Xiaomi Wearable Protobuf (`0xFE95` / `0051` / `0052` / `0053`) để đẩy bản đồ vector sang mini-app `com.bandmaps.vela`.
  - **ANCS dự phòng (qua Mi Fitness):** Đẩy chỉ đường từng chặng và cảnh báo quá tốc độ qua iOS Notification -> Mi Fitness -> Mi Band 10 **dùng được ngay mà không cần AuthKey hay cài `.rpk`**.
- **Chế độ Chạy thử mô phỏng (Simulation):** Cho phép chạy thử toàn bộ lộ trình ngay tại nhà để kiểm tra giao diện dẫn đường, cảnh báo tốc độ và màn hình Mi Band 10.

---

## Phần 1: Build file `.ipa` tự động trên GitHub (không cần máy Mac)

Vì máy tính của bạn chạy Windows, dự án đã tích hợp sẵn **GitHub Actions** (`.github/workflows/build-ios-ipa.yml`):

1. Tạo một repository mới trên GitHub (có thể để **Private** hoặc **Public**).
2. Mở PowerShell trong thư mục dự án và đẩy mã nguồn lên GitHub:
   ```powershell
   git init
   git add .
   git commit -m "Initial BandMaps Clone for iPhone 12 Pro + Mi Band 10"
   git branch -M main
   git remote add origin https://github.com/<ten-cua-ban>/BandMapsClone.git
   git push -u origin main
   ```
3. Mở tab **Actions** trên GitHub -> chọn workflow **Build BandMaps iOS (.ipa)** -> đợi khoảng 2–4 phút build trên máy ảo `macos-15`.
4. Tải file **`BandMaps-iOS-IPA.zip`** ở mục **Artifacts**, giải nén để lấy **`BandMaps-unsigned.ipa`**.

---

## Phần 2: Cài `.ipa` lên iPhone 12 Pro từ Windows (Sideloadly)

1. Cài **iTunes** (bản trực tiếp từ Apple, không phải Microsoft Store) và **Sideloadly** trên Windows.
2. Cắm **iPhone 12 Pro** vào máy tính bằng cáp Lightning và chọn **Tin cậy máy tính này**.
3. Kéo thả file **`BandMaps-unsigned.ipa`** vào Sideloadly -> nhập Apple ID của bạn -> bấm **Start**.
4. Trên iPhone 12 Pro:
   - Vào **Cài đặt → Cài đặt chung → Quản lý VPN & Thiết bị** -> chọn Apple ID của bạn -> bấm **Tin cậy**.
   - Nếu chạy iOS 16+, bật **Chế độ nhà phát triển** (*Cài đặt → Quyền riêng tư & Bảo mật → Chế độ nhà phát triển*).
5. Mở **BandMaps** và cấp quyền:
   - **Vị trí:** Chọn *Luôn luôn* (để dẫn đường tiếp tục chạy khi khóa màn hình bỏ túi).
   - **Bluetooth:** *Cho phép*.
   - **Thông báo:** *Cho phép*.

---

## Phần 3: Kết nối với Xiaomi Smart Band 10

### Cách nhanh nhất (dùng ngay trong 1 phút — ANCS qua Mi Fitness)
1. Đảm bảo Mi Band 10 đã kết nối với ứng dụng **Mi Fitness** chính chủ trên iPhone 12 Pro.
2. Trong **Mi Fitness → Thiết bị → Thông báo ứng dụng**, bật cho phép nhận thông báo từ **BandMaps**.
3. Trong app **BandMaps**, bấm nút **Band 10** ở góc trên phải -> chọn chế độ **Kết hợp** hoặc **Thông báo ANCS**.
4. Bắt đầu dẫn đường hoặc bấm **Chạy thử** — mọi khúc rẽ và cảnh báo quá tốc độ sẽ đẩy ngay lên cổ tay!

### Chế độ đầy đủ (Hiển thị bản đồ mini trên màn hình Mi Band 10 qua Vela `.rpk` + AuthKey)
1. **Build mini-app `.rpk`:**
   - Cài **Xiaomi Vela QuickApp Studio (AIoT IDE)** hoặc `aiot-toolkit` trong thư mục `vela-rpk/`:
     ```powershell
     cd vela-rpk
     npm install
     npm run build
     ```
   - File `.rpk` đầu ra (`com.bandmaps.vela`) được cài lên Mi Band 10 thông qua công cụ cài QuickApp cộng đồng (như AstroBox / Mi Band 10 Vela installer).
2. **Lấy `AuthKey` (`encrypt_key` 32 ký tự hex) và `phone_id`:**
   - Dùng công cụ trích xuất token tài khoản Xiaomi hoặc từ bản sao lưu Mi Fitness.
   - Mở **BandMaps → Kết nối Mi Band 10**, dán **AuthKey** và **Phone ID**, sau đó bấm **Quét Mi Band 10** để kết nối BLE trực tiếp.

> **Lưu ý kỹ thuật quan trọng về firmware Xiaomi Smart Band 10:**
> Xiaomi thường xuyên cập nhật giao thức mã hóa BLE và chứng chỉ ký Interconnect trên các bản firmware HyperOS/Vela mới. Do đó app được thiết kế mặc định ở chế độ **Kết hợp (BLE + ANCS dự phòng)** để đảm bảo bạn luôn nhận được chỉ đường ổn định trên iPhone 12 Pro ngay cả khi firmware Band 10 thay đổi cơ chế xác thực BLE.
