# Báo cáo kỹ thuật MeoRemote

## Tóm tắt

MeoRemote cho phép xem và điều khiển một máy Mac từ trình duyệt, qua Cloudflare Tunnel. Trên đường truyền giả lập 4 Mbps có sẵn độ trễ 80 ms, bản này giữ được 50 hình/giây với độ trễ 89 ms.

Chưa kiểm tra lúc máy đang khoá màn hình, và chưa đo tốc độ video qua Cloudflare thật.

## Cách hoạt động

```
Trình duyệt  <-- HTTPS/WebSocket -->  Cloudflare  <-- tunnel -->  cloudflared  <-->  MeoRemote (127.0.0.1:8765)
```

| File | Việc |
|---|---|
| `Sources/Streamer.swift` | Quay màn hình (ScreenCaptureKit), nén H.264 (VideoToolbox), tự chỉnh bitrate |
| `Sources/Input.swift` | Đưa chuột và phím vào macOS (CGEvent) |
| `Sources/HTTP.swift` | HTTP và WebSocket, chỉ nghe loopback |
| `Sources/Auth.swift` | Mật khẩu, phiên đăng nhập, chống dò |
| `Sources/Hub.swift` | Định tuyến và phiên điều khiển |
| `Sources/Tunnel.swift` | Chạy và theo dõi `cloudflared` |
| `Sources/main.swift` | App trên thanh menu |
| `web/` | Giao diện, giải mã video bằng WebCodecs |

### Vì sao mượt

- **Bỏ khung trước khi nén.** Mạng không kịp thì khung bị bỏ trước bộ nén, nên hình không vỡ và người xem luôn thấy khung mới nhất.
- **Không để dồn hàng.** Trình duyệt xác nhận từng khung. Khung cũ nhất chờ quá độ trễ gốc cộng 60 ms thì ngừng gửi thêm và hạ bitrate.
- **Con trỏ do trình duyệt vẽ**, nên không trễ theo video.
- **Màn hình đứng yên** thì khung cuối được nén lại vài lần cho nét, sau đó gần như không tốn băng thông.

## Kết quả đo

Đo trên MacBook Pro chip Apple M6, macOS 27.3, mức **Cân bằng** (rộng 1920 điểm ảnh). Trên màn hình có một ô nhiễu nhỏ đổi liên tục. Mạng được giả lập ngay trên máy.

| Mạng giả lập | Hình/giây | Băng thông dùng | Độ trễ giữa | Độ trễ p95 |
|---|---|---|---|---|
| 20 Mbps, trễ sẵn 40 ms | 58 | 12,7 Mbps | 44 ms | 52 ms |
| 4 Mbps, trễ sẵn 80 ms | 50 | 3,2 Mbps | 89 ms | 189 ms |
| 1,5 Mbps, trễ sẵn 160 ms | 24 | 1,1 Mbps | 175 ms | 291 ms |

Độ trễ là thời gian một gói đi và về trong lúc đang phát video, chưa gồm thời gian nén, giải mã và hiển thị. Mỗi dòng là một lần đo 14 giây.

## Đã kiểm tra

| Phần | Kết quả |
|---|---|
| Chưa đăng nhập, sai nguồn gốc (Origin) | Bị chặn (401, 403) |
| Gửi 8 lần sai mật khẩu cùng lúc | Chỉ 5 lần được xử lý, còn lại bị khoá |
| Chuột trái, phải, cuộn, phím, tiếng Việt có dấu | Đưa vào máy thật thành công |
| Cử chỉ cảm ứng | Đạt, thử bằng sự kiện giả lập trong trình duyệt |
| Bị người khác chiếm phiên, vào lại, đăng xuất | Đạt |
| Tên miền riêng qua Cloudflare | Trang đăng nhập hoạt động, một vòng khoảng 70 ms |

## Hai vấn đề đã gặp

**Quyền điều khiển trên macOS 27.3.** Người dùng giờ có thể chỉ cho phép từng app. Khi đó `AXIsProcessTrusted()` vẫn trả về `true` nhưng chuột và phím bị macOS bỏ mà không báo lỗi. Cách đúng là gọi `AXIsProcessTrustedWithOptions` với `kAXTrustedCheckTargetAllApplications`.

**Link miễn phí lên chậm.** `cloudflared` báo đã nối sau vài giây, nhưng DNS của link có lần mất gần 10 phút, có lần hơn 10 phút vẫn chưa có. App tự kiểm tra và chỉ hiện link khi nó đã sống.

## Giới hạn

- Chưa thử khi máy khoá màn hình. Hãy tự thử trước khi trông cậy vào nó lúc đi vắng.
- Chưa đo video qua Cloudflare thật, chưa thử trên điện thoại thật và trên Mac chip Intel.
- Không truyền âm thanh, không gửi file, clipboard chỉ có chữ.
- Chưa có xác thực hai lớp. Muốn chặt hơn thì đặt thêm Cloudflare Access phía trước tên miền.
- Mã nguồn chưa được bên thứ ba kiểm tra bảo mật.
