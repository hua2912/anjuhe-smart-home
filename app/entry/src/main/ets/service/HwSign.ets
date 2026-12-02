/**
 * 华为云 APIG 鉴权：V11-HMAC-SHA256（派生 AK/SK 签名）。
 *
 * 为什么不是普通的 SDK-HMAC-SHA256：
 *   IoTDA「基础版」接入地址用通用 AK/SK 签名，而「标准版 / 企业版」接入地址
 *   （域名形如 xxx.st1.iotda-app.xxx.myhuaweicloud.com）要求派生签名，即
 *   V11-HMAC-SHA256 + HKDF 派生密钥 + 服务名 iotdm，否则一律 401。
 *
 * 三步：
 *   1. 规范化请求 creq = 方法 + 路径（末尾补 /）+ 查询串 + 签名头 + 头名列表 + 空体 SHA256
 *   2. 待签名串 sts = "V11-HMAC-SHA256" + 完整时间戳 + info + SHA256(creq)
 *   3. 签名密钥 = hex(HKDF-SHA256(ikm=SK, salt=AK, info))，签名 = HMAC(该十六进制串, sts)
 *
 * 只用平台的同步摘要接口做 SHA256，HMAC 与 HKDF 在其上自实现，
 * 避免 SymKeyGenerator 对密钥长度的额外约束。
 */
import { cryptoFramework } from '@kit.CryptoArchitectureKit';

/** 空请求体的 SHA256（固定值） */
const EMPTY_HASH: string = 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
/** HMAC 分组长度（SHA256 为 64 字节） */
const BLOCK: number = 64;
const HEX_CHARS: string = '0123456789abcdef';
const SIGNED_HEADERS: string = 'content-type;host;x-sdk-date';

/**
 * 字符串 → UTF-8 字节。
 *
 * 不用 TextEncoder：ArkTS 的 ndk 版本在部分 API 上取不到，且手动实现更可控。
 * 四段分支分别处理 ASCII / 2 字节 / 代理对（4 字节）/ 3 字节 ——
 * 漏掉代理对分支会把 emoji 和部分生僻字编成乱码，签名立刻对不上。
 */
function utf8(s: string): Uint8Array {
  const out: number[] = [];
  for (let i = 0; i < s.length; i++) {
    const c: number = s.charCodeAt(i);
    if (c < 0x80) {
      out.push(c);
    } else if (c < 0x800) {
      out.push(0xc0 | (c >> 6));
      out.push(0x80 | (c & 0x3f));
    } else if (c >= 0xd800 && c <= 0xdbff && i + 1 < s.length) {
      const c2: number = s.charCodeAt(++i);
      const cp: number = 0x10000 + ((c - 0xd800) << 10) + (c2 - 0xdc00);
      out.push(0xf0 | (cp >> 18));
      out.push(0x80 | ((cp >> 12) & 0x3f));
      out.push(0x80 | ((cp >> 6) & 0x3f));
      out.push(0x80 | (cp & 0x3f));
    } else {
      out.push(0xe0 | (c >> 12));
      out.push(0x80 | ((c >> 6) & 0x3f));
      out.push(0x80 | (c & 0x3f));
    }
  }
  return new Uint8Array(out);
}

/** 拼接两段字节；签名里要反复做 ipad+msg、opad+inner 这种拼接 */
function concat(a: Uint8Array, b: Uint8Array): Uint8Array {
  const r: Uint8Array = new Uint8Array(a.length + b.length);
  r.set(a, 0);
  r.set(b, a.length);
  return r;
}

/**
 * 用系统 CryptoArchitectureKit 算 SHA256（同步接口）。
 *
 * 这里没有自己实现，是因为它**没有密钥长度约束**，可以直接用；
 * 而 HMAC 如果也走系统接口就要构造 SymKey，密钥长度被限制在 8/16/24/32，
 * 派生密钥是 64 位十六进制串（32 字节）刚好能用、但换算法就崩，所以 HMAC 自己写。
 */
export function sha256(bytes: Uint8Array): Uint8Array {
  const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
  md.updateSync({ data: bytes });
  const out: cryptoFramework.DataBlob = md.digestSync();
  return out.data;
}

export function sha256Hex(text: string): string {
  return hex(sha256(utf8(text)));
}

/** SHA256 后转十六进制 —— 规范化请求和待签名串里用的都是 hex 形态 */
export function sha256Hex(text: string): string {
  return hex(sha256(utf8(text)));
}

/**
 * HMAC-SHA256（RFC 2104），在系统的 SHA256 之上手写。
 *
 * 结构：key 超过分组长度先哈希；不足 64 字节右侧补 0；
 * 然后 H((K^opad) || H((K^ipad) || msg))。
 *
 * ⚠️ 两个常数不能写错：ipad 是 0x36、opad 是 0x5c。
 * 写反了不会报错，只会得到一串"看起来正常"的签名，然后被平台 401 拒绝 ——
 * 排查时最耗时间的一类问题。
 */
export function hmacSha256(key: Uint8Array, msg: Uint8Array): Uint8Array {
  const k: Uint8Array = key.length > BLOCK ? sha256(key) : key;
  const pad: Uint8Array = new Uint8Array(BLOCK);
  pad.set(k, 0);
  const ipad: Uint8Array = new Uint8Array(BLOCK);
  const opad: Uint8Array = new Uint8Array(BLOCK);
  for (let i = 0; i < BLOCK; i++) {
    ipad[i] = pad[i] ^ 0x36;
    opad[i] = pad[i] ^ 0x5c;
  }
  const inner: Uint8Array = sha256(concat(ipad, msg));
  return sha256(concat(opad, inner));
}

/**
 * 字节 → 小写十六进制。
 *
 * 必须补前导 0：一个字节是 0x0f 时要输出 "0f" 而不是 "f"，
 * 少一位会让整串长度错位，规范化请求与平台算出来的哈希完全不同。
 */
export function hex(bytes: Uint8Array): string {
  let s: string = '';
  for (let i = 0; i < bytes.length; i++) {
    const v: number = bytes[i];
    s += HEX_CHARS.charAt(v >> 4) + HEX_CHARS.charAt(v & 0x0f);
  }
  return s;
}

/** 20261029T120408Z（UTC，秒级） */
export function isoBasicUtc(d: Date): string {
  const p = (n: number): string => n < 10 ? '0' + n.toString() : n.toString();
  return d.getUTCFullYear().toString() + p(d.getUTCMonth() + 1) + p(d.getUTCDate()) +
    'T' + p(d.getUTCHours()) + p(d.getUTCMinutes()) + p(d.getUTCSeconds()) + 'Z';
}

/** HKDF-SHA256 派生密钥：prk = HMAC(key=AK, msg=SK)，okm = HMAC(prk, info + 0x01) */
export function derivedKey(ak: string, sk: string, info: string): string {
  const prk: Uint8Array = hmacSha256(utf8(ak), utf8(sk));
  const okm: Uint8Array = hmacSha256(prk, concat(utf8(info), new Uint8Array([1])));
  return hex(okm);
}

/** 生成一次 GET 请求所需的鉴权头（Content-Type / X-Sdk-Date / Authorization） */
export function v11Headers(ak: string, sk: string, host: string, path: string,
  query: string, region: string, service: string): Record<string, string> {
  const xdate: string = isoBasicUtc(new Date());
  const info: string = xdate.substring(0, 8) + '/' + region + '/' + service;
  const canonPath: string = path.endsWith('/') ? path : path + '/';

  const canonicalHeaders: string =
    'content-type:application/json\nhost:' + host + '\nx-sdk-date:' + xdate + '\n';
  const creq: string = 'GET\n' + canonPath + '\n' + query + '\n' +
    canonicalHeaders + '\n' + SIGNED_HEADERS + '\n' + EMPTY_HASH;
  const sts: string = 'V11-HMAC-SHA256\n' + xdate + '\n' + info + '\n' + sha256Hex(creq);

  const key: string = derivedKey(ak, sk, info);
  const sig: string = hex(hmacSha256(utf8(key), utf8(sts)));

  return {
    'Content-Type': 'application/json',
    'X-Sdk-Date': xdate,
    'Authorization': 'V11-HMAC-SHA256 Credential=' + ak + '/' + info +
      ', SignedHeaders=' + SIGNED_HEADERS + ', Signature=' + sig
  } as Record<string, string>;
}
