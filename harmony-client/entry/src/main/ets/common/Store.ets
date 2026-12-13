import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { Account, Lesson, LessonEntry, Presentation } from './Models';
import { SecureVault } from './SecureVault';

const STORE_NAME: string = 'hyacinthus_store';
const KEY_ACCOUNTS: string = 'accounts';
const KEY_ACTIVE: string = 'activeUid';

/**
 * 账号与内存态。课程数据只保存在内存，不写入磁盘。
 */
export class Store {
  private static instance: Store | null = null;
  private data: preferences.Preferences | null = null;

  accounts: Account[] = [];
  activeUid: string = '';
  lessons: Lesson[] = [];
  statusText: string = '';
  busy: boolean = false;
  /** lessonId -> 已拉取到的课件 */
  presentations: Map<string, Presentation> = new Map();
  /** lessonId -> 本次进入课堂的会话 */
  entries: Map<string, LessonEntry> = new Map();

  static shared(): Store {
    if (Store.instance === null) {
      Store.instance = new Store();
    }
    return Store.instance;
  }

  async init(context: common.Context): Promise<void> {
    if (this.data !== null) {
      return;
    }
    this.data = await preferences.getPreferences(context, STORE_NAME);
    const raw = await this.data.get(KEY_ACCOUNTS, '[]') as string;
    let plain = raw;
    if (SecureVault.isEncrypted(raw)) {
      try {
        plain = await SecureVault.decrypt(raw);
      } catch (error) {
        // 密钥失效（例如系统恢复）时宁可让用户重新登录，也不回退到明文
        plain = '[]';
      }
    }
    try {
      this.accounts = JSON.parse(plain) as Account[];
    } catch (error) {
      this.accounts = [];
    }
    if (this.accounts.length > 0 && !SecureVault.isEncrypted(raw)) {
      // 旧版本明文：立即加密覆盖
      await this.persist();
    }
    this.activeUid = await this.data.get(KEY_ACTIVE, '') as string;
  }

  active(): Account | null {
    for (const account of this.accounts) {
      if (account.uid === this.activeUid) {
        return account;
      }
    }
    return this.accounts.length > 0 ? this.accounts[0] : null;
  }

  async saveAccount(account: Account): Promise<void> {
    let replaced = false;
    for (let i = 0; i < this.accounts.length; i++) {
      if (this.accounts[i].uid === account.uid) {
        this.accounts[i] = account;
        replaced = true;
        break;
      }
    }
    if (!replaced) {
      this.accounts.push(account);
    }
    this.activeUid = account.uid;
    await this.persist();
  }

  async activate(uid: string): Promise<void> {
    this.activeUid = uid;
    await this.persist();
  }

  async remove(uid: string): Promise<void> {
    const next: Account[] = [];
    for (const account of this.accounts) {
      if (account.uid !== uid) {
        next.push(account);
      }
    }
    this.accounts = next;
    if (this.activeUid === uid) {
      this.activeUid = this.accounts.length > 0 ? this.accounts[0].uid : '';
    }
    await this.persist();
  }

  private async persist(): Promise<void> {
    if (this.data === null) {
      return;
    }
    await this.data.put(KEY_ACCOUNTS, await SecureVault.encrypt(JSON.stringify(this.accounts)));
    await this.data.put(KEY_ACTIVE, this.activeUid);
    await this.data.flush();
  }

  cachePresentation(entry: LessonEntry): void {
    if (entry.presentation !== null) {
      this.presentations.set(entry.lessonId, entry.presentation);
    }
  }
}
