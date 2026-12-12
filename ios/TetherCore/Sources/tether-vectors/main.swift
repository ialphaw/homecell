// Generates protocol/vectors.json from fixed inputs with CryptoKit.
// Usage: swift run tether-vectors <output path>
import CryptoKit
import Foundation
@testable import TetherCore

func key(_ label: String) -> P256.KeyAgreement.PrivateKey {
    let scalar = Data(SHA256.hash(data: Data(label.utf8)))
    return try! P256.KeyAgreement.PrivateKey(rawRepresentation: scalar)
}

func bytes(_ label: String, _ n: Int) -> Data { Data(SHA256.hash(data: Data(label.utf8))).prefix(n) }

func handshakeVector(mode: HandshakeMode) -> [String: Any] {
    let sP = key("tether test s_P"), sC = key("tether test s_C")
    let eP = key("tether test e_P \(mode)"), eC = key("tether test e_C \(mode)")
    let nC = bytes("tether test n_C \(mode)", 16), nP = bytes("tether test n_P \(mode)", 16)
    let token: Data? = mode == .pair ? bytes("tether test token", 16) : nil

    let central = CentralHandshake(staticKey: sC, peerStatic: sP.publicKey.x963Representation,
                                   token: token, ephemeral: eC, nonce: nC)
    let peripheral = PeripheralHandshake(staticKey: sP, ephemeral: eP, nonce: nP)
    let hello = central.hello()
    let ack = try! peripheral.receiveHello(hello, paired: sC.publicKey.x963Representation, token: token)
    let (cSession, cFin) = try! central.receive(ack)
    let (pSession, pFin) = try! peripheral.receiveFinish(cFin)
    try! CentralHandshake.verifyFinish(cSession, keys: central.keys!, record: pFin)

    let ping = try! Control.encode(MsgType.ping, PingBody(ts: 1_700_000_000_000), id: 1)
    let c2p1 = try! cSession.seal(channel: Proto.channelControl, ping)
    let frame = AudioFrame(codec: .pcmu, seq: 7, payload: G711.encode([0, 1000, -1000, 32767])).encoded()
    let p2c1 = try! pSession.seal(channel: Proto.channelAudio, frame)
    _ = try! pSession.open(c2p1)
    _ = try! cSession.open(p2c1)

    let k = central.keys!
    return [
        "mode": mode == .pair ? "pair" : "resume",
        "s_P_priv": sP.rawRepresentation.hex, "S_P": sP.publicKey.x963Representation.hex,
        "s_C_priv": sC.rawRepresentation.hex, "S_C": sC.publicKey.x963Representation.hex,
        "e_P_priv": eP.rawRepresentation.hex, "E_P": eP.publicKey.x963Representation.hex,
        "e_C_priv": eC.rawRepresentation.hex, "E_C": eC.publicKey.x963Representation.hex,
        "n_C": nC.hex, "n_P": nP.hex,
        "token": token?.hex ?? "",
        "dh1": try! KeySchedule.ecdh(eC, eP.publicKey.x963Representation).hex,
        "dh2": try! KeySchedule.ecdh(eC, sP.publicKey.x963Representation).hex,
        "dh3": try! KeySchedule.ecdh(sC, eP.publicKey.x963Representation).hex,
        "hello_record": hello.encoded().hex,
        "hello_ack_record": ack.encoded().hex,
        "th": k.transcriptHash.hex,
        "k_c2p": k.c2p.hex, "k_p2c": k.p2c.hex,
        "fin_c2p_record": cFin.encoded().hex,
        "fin_p2c_record": pFin.encoded().hex,
        "c2p_ctr1_plain": (Data([Proto.channelControl]) + ping).hex,
        "c2p_ctr1_record": c2p1.encoded().hex,
        "p2c_ctr1_plain": (Data([Proto.channelAudio]) + frame).hex,
        "p2c_ctr1_record": p2c1.encoded().hex,
    ]
}

func rtcAudioVector() -> [String: Any] {
    let c2pRecordKey = bytes("tether test rtc c2p", 32)
    let p2cRecordKey = bytes("tether test rtc p2c", 32)
    let client = RtcAudioCipher(sendRecordKey: c2pRecordKey, recvRecordKey: p2cRecordKey)
    let audio1 = AudioFrame(codec: .opus, seq: 7, payload: Data([1, 2, 3, 4, 5, 6, 7, 8, 9, 10])).encoded()
    let keepalive = Data()
    let audio2 = AudioFrame(codec: .opus, seq: 8, payload: Data([11, 12, 13, 14, 15, 16, 17, 18, 19, 20])).encoded()
    let plaintexts = [audio1, keepalive, audio2]
    let types: [RtcPacketType] = [.audio, .keepalive, .audio]
    let packets: [[String: Any]] = zip(types, plaintexts).map { type, plaintext in
        let counter = client.sendCounter
        let packet = try! client.seal(type, plaintext)
        return ["type": type == .audio ? "audio" : "keepalive",
                "ctr": Int(counter),
                "plaintext": plaintext.hex,
                "packet": packet.hex]
    }
    return [
        "c2p_record_key": c2pRecordKey.hex,
        "p2c_record_key": p2cRecordKey.hex,
        "c2p_derived_key": RtcAudioCipher.deriveKey(c2pRecordKey).withUnsafeBytes { Data($0).hex },
        "p2c_derived_key": RtcAudioCipher.deriveKey(p2cRecordKey).withUnsafeBytes { Data($0).hex },
        "packets": packets,
    ]
}

let sP = key("tether test s_P")
let pairing = PairingCode(peripheralKey: sP.publicKey.x963Representation,
                          token: bytes("tether test token", 16), deviceName: "Android phone · تست")
let pcm: [Int16] = [0, 1, -1, 100, -100, 1000, -1000, 8000, -8000, 32767, -32768]
let out: [String: Any] = [
    "version": 1,
    "handshakes": [handshakeVector(mode: .pair), handshakeVector(mode: .resume)],
    "rtc_audio": rtcAudioVector(),
    "pairing_code": ["string": pairing.string, "link": pairing.link, "S_P": pairing.peripheralKey.hex,
                     "token": pairing.token.hex, "name": pairing.deviceName],
    "g711": ["pcm": pcm.map(Int.init), "ulaw": G711.encode(pcm).hex,
             "decoded": G711.decode(G711.encode(pcm)).map(Int.init)],
    // The same answers from TetherCore's OTPExtractor and the Android client's VerificationCode.
    "otp": [
        ["text": "Your verification code is 482913. Do not share it.", "code": "482913"],
        ["text": "کد تایید شما: ۵۳۲۱۸", "code": "53218"],
        ["text": "Meet at 1930 near gate 4", "code": NSNull()],
        ["text": "G-7741 is your Google verification code.", "code": "7741"],
        ["text": "Amazon: Your one-time password is 908172", "code": "908172"],
        ["text": "Your Uber code: 5521. Reply STOP to unsubscribe", "code": "5521"],
        ["text": "Paid 12,500 USD on 23/11/2024. Your code 445566", "code": "445566"],
        ["text": "Your verification code: 4821\nSent at 14:35 on 1403/08/30", "code": "4821"],
        ["text": "Your code: 1234. Valid until 2024-11-23", "code": "1234"],
        ["text": "کد فعالسازی شما ۷۳۸۲۹۱ است", "code": "738291"],
        ["text": "رمز عبور موقت: 58213", "code": "58213"],
        ["text": "بانک سامان\nرمز پویا خرید: ۳۸۴۷۲۱\nمبلغ: ۲,۵۰۰,۰۰۰ ریال\nزمان: ۱۴:۰۵", "code": "384721"],
        ["text": "کد تأیید ورود: 7203", "code": "7203"],
        ["text": "Telegram code: 77412\n\nDo not give this code to anyone", "code": "77412"],
        ["text": "Your code is 12", "code": NSNull()],
        ["text": "Transfer 5000 toman ref 778899", "code": NSNull()],
        ["text": "کد پیگیری: ۱۲۳۴۵۶۷۸۹۰۱۲", "code": NSNull()],
        ["text": "Meeting on 2024-11-23 at 14:35, room 4021", "code": NSNull()],
        ["text": "Balance: 1,250,000 IRR. Date 1403/08/30", "code": NSNull()],
        ["text": "برداشت ۵۰۰۰۰۰ ریال از کارت ۶۰۳۷**۱۲۳۴ مانده ۲۳۴۵۶۷۸ ریال", "code": NSNull()],
        ["text": "Your package arrives 23.11.2024", "code": NSNull()],
        ["text": "Happy new year 1404!", "code": NSNull()],
        ["text": "رمز پویا: ۸۲۷۱۶۳", "code": "827163"],
        ["text": "123456 is your Instagram code. Don't share it.", "code": "123456"],
        ["text": "WhatsApp code 123-456. Don't share this code with others", "code": "123456"],
        ["text": "Your Apple ID Code is: 905217. Don't share it with anyone.", "code": "905217"],
        ["text": "Bank: OTP 7731 for payment of $1,250.00 with card ****4821. Valid 2 min.", "code": "7731"],
        ["text": "رمز پویا: ۸۲۷۱۶۳\nمبلغ: ۱,۲۵۰,۰۰۰ ریال\nکارت: ۶۰۳۷**۱۲۳۴\nزمان اعتبار: ۱۲۰ ثانیه", "code": "827163"],
        ["text": "بانک ملت\nمبلغ ۲۵۰۰۰۰۰ ریال\nرمز یکبار مصرف ۴۴۹۱۲۰\nتاریخ ۱۴۰۳/۰۸/۳۰ ساعت ۱۴:۳۵", "code": "449120"],
        ["text": "کد ورود به دیجی‌کالا: 61842\nاین کد را در اختیار دیگران قرار ندهید", "code": "61842"],
        ["text": "رمز دوم پویا\nکارت 6219-86**-****-1234\nمبلغ 1250000 ریال\nرمز: 902114", "code": "902114"],
        ["text": "<#> Snapp: Code: 2851 \\nAbCdEfGh123", "code": "2851"],
        ["text": "Your balance is 1,250,000 rials", "code": NSNull()],
        ["text": "خرید از کارت ۶۰۳۷۹۹۱۸۲۷۳۴۵۶۷۸ مبلغ ۵۰۰۰۰۰ ریال مانده ۱۲۳۴۵۶۷ ریال", "code": NSNull()],
        ["text": "Call me on 09121234567 tomorrow", "code": NSNull()],
        ["text": "واریز به حساب: ۱۲۵۰۰۰۰۰ ریال", "code": NSNull()],
        ["text": "رمز پویا: ۸۲۷۱۶۳ مبلغ ۱۰۰ ریال", "code": "827163"],
        ["text": "Your one-time password is 00001234", "code": "00001234"],
        ["text": "OTP:482913", "code": "482913"],
        ["text": "Your verification code: ٠١٢-٣٤٥", "code": "012345"],
        ["text": "۴۸۲ ۹۱۳ is your code", "code": "482913"],
        ["text": "رمز پویای خرید: ۳۸۴۷۲۱\nمبلغ: ۲٬۵۰۰٬۰۰۰ ریال\nزمان: ۱۴:۰۵", "code": "384721"],
        ["text": "کد تأیید ورود:\n٧٢٠٣\nتاریخ: ۱۴۰۳/۰۸/۳۰", "code": "7203"],
        ["text": "اعتبار: ۳۰۰۰ ثانیه\nکد: ۷۷۴۱", "code": "7741"],
        ["text": "Your package is shipping on route 482913.", "code": NSNull()],
        ["text": "Your code is 123456789", "code": NSNull()],
        ["text": "Code notice\nCard: 1234", "code": NSNull()],
        ["text": "Code notice\nDate: 1403-08-30 at 14:35", "code": NSNull()],
        ["text": "Code notice\nTime: 02:1234", "code": NSNull()],
        ["text": "Code notice\nAmount: 5000 IRR", "code": NSNull()],
        ["text": "Code notice\nAmount: 1,250,000", "code": NSNull()],
        ["text": "Code notice\nPhone: +12345678", "code": NSNull()],
        ["text": "رمز پویا\nکارت: ۶۰۳۷**۱۲۳۴", "code": NSNull()],
        ["text": "کد تأیید شما: ۰۱۲۳۴۵", "code": "012345"],
        ["text": "Your code: 012345", "code": "012345"],
        ["text": "Room 7741", "code": NSNull()],
        ["text": "کد تأیید شما: ۰۱۲-۳۴۵", "code": "012345"],
        ["text": "Code notice. Please contact customer support about delivery. Ref 482913", "code": "482913"],
        ["text": "Your verification code for signing in to Example Service is 123456", "code": "123456"],
        ["text": "Your postcode 12345 is on file", "code": NSNull()],
        ["text": "PIN: 4821", "code": "4821"],
        ["text": "کدفعالسازی شما: ۷۳۸۲۹۱", "code": "738291"],
        ["text": "رمزپویا ۴۴۹۱۲۰", "code": "449120"],
    ],
]
let json = try! JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
let path = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "vectors.json"
try! json.write(to: URL(fileURLWithPath: path))
print("wrote \(path)")
