# iphone-remote-agent (IRAgent)

**IRAgent** = [Appium WebDriverAgent](https://github.com/appium/WebDriverAgent) 
+ một file mở rộng [`ir_agent.m`](ir_agent.m) thêm vài HTTP endpoint nhanh dùng cho công cụ điều khiển iPhone từ PC.

*English summary below.*

## Bối cảnh

WebDriverAgent (WDA) là agent kiểm thử UI mã nguồn mở. Nó chạy trên iPhone qua XCTest và nhận lệnh qua HTTP.
Khi dùng WDA để tự động hóa thao tác trên **chính iPhone của mình**, mỗi cú chạm qua `/actions` khá chậm vì 3 lý do:
- WDA dò xem app nào đang mở;
- WDA phân tích chuỗi lệnh theo chuẩn W3C;
- WDA đứng chờ app hết chuyển động, mặc định tới 2 giây.

Repo này **thêm** các endpoint bỏ qua những bước trên. Từ 1.2, [`patch_auth.py`](patch_auth.py) còn vá lớp mạng của WDA để đòi mật khẩu (xem dưới).

| Endpoint | Chức năng |
|---|---|
| `GET /ir/ping` | Báo phiên bản IRAgent và hướng màn hình |
| `POST /ir/tap` | Chạm / chạm nhiều lần / nhấn giữ theo tọa độ điểm (`x`, `y`, `count`, `duration`) |
| `POST /ir/swipe` | Vuốt từ (`x1`,`y1`) tới (`x2`,`y2`) |
| `POST /ir/path` | Cử chỉ 1–5 ngón theo đường đi tùy ý |
| `POST /ir/frame` | Ảnh JPEG thu nhỏ của màn hình (route standalone) |
| `GET /ir/media/status` | (1.1) Quyền Ảnh, file đang chờ trong `Documents/ir_inbox`, các job gần nhất |
| `POST /ir/media/auth` | (1.1) Xin quyền Ảnh (`level`: `add` / `readwrite`), không chờ |
| `POST /ir/media/import` | (1.1) Lưu các file trong inbox vào thư viện Ảnh (`files`, `album?`, `date?`, `keep?`) → `job` |
| `POST /ir/media/clear` | (1.1) Xóa file còn sót trong inbox |

Từ 1.1, PC chép ảnh/video qua cáp vào `Documents/ir_inbox` của app (AFC / house_arrest; app bật `UIFileSharingEnabled`), rồi gọi `/ir/media/import`.
Lưu chạy ở hàng đợi nền nên không chặn chạm/vuốt. Lần đầu iOS hỏi quyền Ảnh cho app.

Nếu màn hình không ở hướng dọc, các endpoint chạm trả lỗi `IR_FALLBACK`. Client nên quay về `/actions` của WDA.

## Mật khẩu (1.2)

WDA gốc nhận lệnh từ bất kỳ ai cùng mạng Wi-Fi. IRAgent 1.2 chặn việc đó:

- PC trao mật khẩu lúc khởi chạy qua biến môi trường `IR_TOKEN` (ít nhất 16 ký tự). Mọi yêu cầu tới cổng 8100 và cổng hình 9100 phải có header `X-IR-Token`. Sai thì nhận 401 hoặc bị cắt kết nối.
- Không có `IR_TOKEN` thì IRAgent chỉ nhận kết nối từ chính iPhone (cáp USB qua usbmux), không nhận từ Wi-Fi.
- IPA không chứa mật khẩu nào.
- Dữ liệu vẫn đi bằng HTTP thường: người nghe lén được mạng Wi-Fi có thể thấy mật khẩu. Chỉ dùng mạng tin cậy.

## Build

Workflow [`.github/workflows/build-iragent.yml`](.github/workflows/build-iragent.yml) chạy 4 bước:
1. Tải mã nguồn WDA từ repo chính thức của Appium (tag mặc định `v16.15.2`).
2. Nối `ir_agent.m` vào `WebDriverAgentLib/Commands/FBCustomCommands.m` và chạy `patch_auth.py`.
3. Build với `CODE_SIGNING_ALLOWED=NO`.
4. Đóng gói thành `IRAgent.ipa` **chưa ký**, kèm giấy phép.

Muốn cài lên máy, người dùng phải tự ký bằng Apple ID / tài khoản developer của mình (Xcode, Sideloadly…).
Repo **không** phát hành bản đã ký và không chứa chứng chỉ, khóa hay thông tin tài khoản nào.

## Tuyên bố miễn trừ trách nhiệm (Disclaimer)

- Đây là dự án cá nhân, **không liên kết, không được bảo trợ hay chứng thực** bởi Apple Inc., Meta Platforms / Facebook, Inc., hay dự án Appium / OpenJS Foundation.
  - "iPhone", "iOS", "Xcode", "XCTest" là nhãn hiệu của Apple Inc.
  - "WebDriverAgent" và "Appium" thuộc về chủ sở hữu tương ứng.
  - Các tên này chỉ dùng để mô tả khả năng tương thích.
- Phần mềm được cung cấp **"NGUYÊN TRẠNG" (AS IS), không có bất kỳ bảo đảm nào**. Tác giả không chịu trách nhiệm cho thiệt hại, mất dữ liệu, khóa tài khoản hay hậu quả nào phát sinh từ việc sử dụng.
- Chỉ dùng trên **thiết bị bạn sở hữu hoặc được phép điều khiển**, cho mục đích hợp pháp như kiểm thử hay tự động hóa cá nhân.
- Người dùng tự chịu trách nhiệm tuân thủ:
  - điều khoản của Apple (Apple Developer Program License Agreement, điều khoản Apple ID);
  - điều khoản sử dụng của từng ứng dụng được tự động hóa;
  - pháp luật hiện hành.
- **Không** dùng phần mềm này để:
  - vượt qua cơ chế bảo mật hay bản quyền;
  - truy cập trái phép;
  - spam, gian lận, tạo tài khoản/tương tác giả;
  - bất kỳ hành vi vi phạm điều khoản dịch vụ hay pháp luật nào khác.
- Endpoint dựa trên API nội bộ (private) của XCTest. Chúng có thể ngừng hoạt động khi Apple cập nhật iOS/Xcode.

## Giấy phép

- Phần mở rộng trong repo này (`ir_agent.m`, `patch_auth.py`, workflow, tài liệu) dùng giấy phép **BSD 3-Clause**, xem [LICENSE](LICENSE).
- WebDriverAgent © 2015-present Facebook, Inc. và những người đóng góp, dùng giấy phép BSD. Toàn văn nằm trong [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Bản build kèm theo giấy phép này.

---

## English summary

IRAgent is Appium WebDriverAgent plus one additive source file, `ir_agent.m`, and a small build-time patch, `patch_auth.py`, that requires a token (`IR_TOKEN` / `X-IR-Token`) on the control and MJPEG ports.
- The file adds low-latency coordinate endpoints under `/ir/*` for automating **your own** iOS devices.
- The CI workflow fetches the official WDA source, appends the extension and builds an **unsigned** IPA. Users sign it themselves.
- This project is not affiliated with or endorsed by Apple, Meta/Facebook or the Appium project. All trademarks belong to their owners.
- It is provided AS IS, without warranty. Use it only on devices you own or are authorized to control, and in compliance with Apple's terms, the terms of the apps you automate, and applicable law.
- Licensing: BSD 3-Clause for this repo's code. WebDriverAgent is under its own BSD license; see `THIRD_PARTY_NOTICES.md`.
