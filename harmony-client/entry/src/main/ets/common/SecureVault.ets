import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';

/**
 * 账号凭据的落盘加密。
 *
 * 使用系统 Asset Store（资产存储）：系统会为条目生成不可导出的密钥并做完整性保护，
 * 应用只拿到「别名」，明文/密钥都不会落到 preferences 或应用沙箱里。
 * 之前直接用 HUKS 会话做 AES-GCM，在部分设备上 decrypt 阶段 HUKS 服务初始化失败
 * （-30 / 401），因此改走系统封装的 Asset 接口。
 */
export class SecureVault {
  private static readonly ALIAS: string = 'hyacinthus.accounts.v1';
  /** preferences 里只保存这个标记，真实数据在资产库里。 */
  private static readonly PREFIX: string = 'v1.asset';

  static isEncrypted(value: string): boolean {
    return value.startsWith('v1.');
  }

  private static aliasBytes(): Uint8Array {
    return new util.TextEncoder().encodeInto(SecureVault.ALIAS);
  }

  private static async read(): Promise<Uint8Array | null> {
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, SecureVault.aliasBytes());
    query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
    const rows: asset.AssetMap[] = await asset.query(query);
    if (rows.length === 0) {
      return null;
    }
    const secret = rows[0].get(asset.Tag.SECRET);
    if (secret === undefined || secret === null) {
      return null;
    }
    return secret as Uint8Array;
  }

  /** 把明文写入资产库，返回给 preferences 保存的标记。 */
  static async encrypt(plain: string): Promise<string> {
    const attributes: asset.AssetMap = new Map();
    attributes.set(asset.Tag.ALIAS, SecureVault.aliasBytes());
    attributes.set(asset.Tag.SECRET, new util.TextEncoder().encodeInto(plain));
    attributes.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
    // 资产库的 update 在不同 SDK 上签名不一致，统一用「先删后加」覆盖，避免版本差异。
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, SecureVault.aliasBytes());
    try {
      await asset.remove(query);
    } catch (error) {
      // 条目不存在时忽略
    }
    await asset.add(attributes);
    return SecureVault.PREFIX;
  }

  static async decrypt(stored: string): Promise<string> {
    const secret = await SecureVault.read();
    if (secret === null) {
      throw new Error('账号凭据不存在，请重新扫码登录');
    }
    return util.TextDecoder.create('utf-8').decodeToString(secret);
  }

  /** 清除资产库里的账号凭据。 */
  static async clear(): Promise<void> {
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, SecureVault.aliasBytes());
    try {
      await asset.remove(query);
    } catch (error) {
      hilog.warn(0x0000, 'Hyacinthus', 'vault clear failed: %{public}s', (error as Error).message);
    }
  }
}
