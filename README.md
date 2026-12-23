# MeoRemote

Điều khiển máy Mac của bạn từ trình duyệt bất kỳ, qua Cloudflare Tunnel, đăng nhập bằng tài khoản và mật khẩu do bạn đặt.

*Control your Mac from any web browser over a Cloudflare Tunnel. Native Swift app, hardware H.264, no router setup.*

- Video H.264 nén bằng phần cứng, tối đa 60 hình/giây, tự giảm bitrate khi mạng yếu
- Chuột, bàn phím, phím tắt, clipboard chữ hai chiều, nhiều màn hình
- Dùng được trên điện thoại: thao tác kiểu trackpad, phóng to, gõ tiếng Việt
- Không cần mở port trên router, không cần thư viện ngoài

> **Lưu ý:** ai đăng nhập được là điều khiển được toàn bộ máy của bạn. Chỉ cài trên máy của chính bạn, dùng mật khẩu dài và không dùng lại ở nơi khác.

## Cần có

- macOS 14 trở lên (đã chạy thử trên macOS 27.3, chip Apple)
- Xcode hoặc Command Line Tools: `xcode-select --install`
- [Homebrew](https://brew.sh), để cài `cloudflared`
- Trình duyệt ở máy điều khiển: Chrome/Edge 94, Safari 16.4 hoặc Firefox 130 trở lên

## Cài đặt

Trong thư mục vừa tải về:

```bash
./CHAY_REMOTE.command
```

Lệnh này cài `cloudflared` nếu chưa có, build app rồi mở app. App không có cửa sổ, chỉ có **biểu tượng màn hình trên thanh menu**.

1. **Đặt tài khoản và mật khẩu** khi được hỏi (từ 10 ký tự). Chưa đặt thì tunnel không mở.
2. **Cấp quyền** trong System Settings → Privacy & Security:
   - **Screen Recording** để xem màn hình.
   - **Accessibility** để dùng chuột, phím. Từ macOS 27.3 phải cho MeoRemote điều khiển **toàn bộ máy và mọi app** ("Control your entire Mac and all apps"). Chỉ cho từng app thì sẽ xem được mà không bấm được.
3. **Thoát app rồi mở lại** để nhận quyền.
4. Bấm biểu tượng → **Chép link** → mở ở máy khác.

## Link truy cập

**Link miễn phí:** app tự xin link `trycloudflare.com`, không cần tài khoản Cloudflare. Link đổi mỗi lần mở app, và có khi mất 10 phút hoặc hơn mới hoạt động.

**Tên miền riêng (nên dùng):** cần một tên miền đang quản lý trên Cloudflare.

1. Cloudflare Zero Trust → Networks → Tunnels → tạo tunnel, chép **token**. Không cần chạy lệnh `cloudflared service install` mà Cloudflare gợi ý, app tự chạy tunnel.
2. Thêm Public Hostname, ví dụ `remote.example.com`, loại `HTTP`, trỏ về `localhost:8765`.
3. Menu app → **Dùng tên miền riêng…** → điền link và dán token.

## Thao tác trên điện thoại

| Thao tác | Tác dụng |
|---|---|
| Rê một ngón | Di chuột |
| Chạm | Bấm trái |
| Giữ rồi kéo | Kéo thả |
| Chạm hai ngón | Bấm phải |
| Rê hai ngón | Cuộn |
| Chụm hai ngón | Phóng to |

## Hay gặp

| Hiện tượng | Cách xử lý |
|---|---|
| Xem được nhưng không bấm được | Chưa cho điều khiển toàn bộ máy (bước 2), hoặc chưa mở lại app |
| Con trỏ nhảy lung tung | Bạn đang mở link trên chính máy Mac đó, hãy dùng máy khác |
| Link không mở được | Link miễn phí mới có thể cần 10 phút hoặc hơn, menu sẽ hiện link khi nó đã sống |
| Hình giật | Nút cài đặt trên web → **Tiết kiệm** |
| Mất quyền sau khi build lại | App ký ad-hoc nên phải cấp lại. Có chứng chỉ thì build bằng `SIGN_ID="tên chứng chỉ" ./build.sh` |

## Bảo mật

- Server chỉ nghe ở `127.0.0.1`, bên ngoài chỉ vào được qua tunnel.
- Mật khẩu lưu dạng PBKDF2-SHA256. Sai 5 lần thì khoá IP đó 15 phút.
- Phiên đăng nhập sống 12 giờ và mất khi app tắt. Mỗi lúc chỉ một người điều khiển.
- Khi có người đang xem, biểu tượng đổi thành con mắt. Bấm vào để xem IP hoặc ngắt.
- Cloudflare giải mã HTTPS ở máy chủ của họ, nên về kỹ thuật họ nằm giữa đường truyền.

Tài khoản và token nằm ở `~/Library/Application Support/MeoRemote/config.json`, **ngoài thư mục mã nguồn**. Đừng đưa file đó lên git. Lỡ lộ token tunnel thì vào Cloudflare đổi token mới ngay.

## Phát triển

`Sources/` là app Swift, `web/` là giao diện web.

```bash
./build.sh
```

```bash
./tests/run.sh
```

Cách hoạt động, số liệu đo và các giới hạn: [docs/BAO_CAO.md](docs/BAO_CAO.md).

## Giấy phép

[MIT](LICENSE): dùng, sửa và chia sẻ lại thoải mái.
