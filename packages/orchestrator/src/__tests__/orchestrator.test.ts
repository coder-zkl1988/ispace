import { describe, expect, it } from 'vitest';
import { DEFAULT_QUOTAS } from '@ispace/contracts';
import { MockOrchestrator, backendUrlPath, createOrchestrator, DokployOrchestrator } from '../index.js';

describe('后端应用路径', () => {
  it('形如 /svc/{user}/{app}', () => {
    expect(backendUrlPath('lixiao', 'paiban-api')).toBe('/svc/lixiao/paiban-api');
  });
});

describe('限额必须在建应用时强制写入', () => {
  it('createBackendApp 内部即写限额，不依赖调用方', async () => {
    // 这是技术方案 §4.4 的硬要求：单机 Dokploy 无强多租户隔离，
    // 限额是资源兜底的唯一手段。若交给调用方，一次漏调就意味着
    // 一个没有任何上限的后端能拖垮同机其他服务。
    const o = new MockOrchestrator();
    const ref = await o.createBackendApp({ username: 'lixiao', name: 'api' });
    const rec = o.apps.get(ref.id)!;
    expect(rec.limits).toEqual({
      cpu: DEFAULT_QUOTAS.backendCpuLimit,
      memoryMb: DEFAULT_QUOTAS.backendMemLimitMb,
    });
  });

  it('限额值与设计稿一致', () => {
    expect(DEFAULT_QUOTAS.backendCpuLimit).toBe(0.5);
    expect(DEFAULT_QUOTAS.backendMemLimitMb).toBe(512);
  });

  it('调用方传了策略限额就用策略的，不再回落默认值', async () => {
    // 这正是线上出过的偏差：平台策略改成 4 核 / 8 GB 后，建应用时没把值
    // 传下来，Dokploy 里建出来的容器仍是 0.5 核 / 512 MB。
    const o = new MockOrchestrator();
    const ref = await o.createBackendApp({
      username: 'lixiao',
      name: 'api',
      limits: { cpu: 4, memoryMb: 8192 },
    });
    expect(o.apps.get(ref.id)!.limits).toEqual({ cpu: 4, memoryMb: 8192 });
  });
});

describe('Mock 编排器', () => {
  it('绑定路径后可查', async () => {
    const o = new MockOrchestrator();
    const ref = await o.createBackendApp({ username: 'a', name: 'b' });
    await o.bindPath(ref, 'ispace.example.com', '/svc/a/b', 3000);
    expect(o.apps.get(ref.id)!.bindings).toEqual(['ispace.example.com/svc/a/b']);
  });

  it('操作不存在的应用会明确报错而非静默', async () => {
    const o = new MockOrchestrator();
    await expect(o.setLimits({ id: 'nope', urlPath: '/x' }, { cpu: 1, memoryMb: 1 }))
      .rejects.toThrow(/不存在/);
  });

  it('remove 后状态查询返回 failed 而非抛错', async () => {
    const o = new MockOrchestrator();
    const ref = await o.createBackendApp({ username: 'a', name: 'b' });
    await o.remove(ref);
    expect(await o.getStatus(ref)).toBe('failed');
  });
});

describe('实现选择', () => {
  it('有 Dokploy 配置时用 Dokploy', () => {
    const o = createOrchestrator({ DOKPLOY_URL: 'http://x', DOKPLOY_TOKEN: 't' } as NodeJS.ProcessEnv);
    expect(o).toBeInstanceOf(DokployOrchestrator);
  });

  it('缺配置时回落 Mock——本地开发无需额外设置', () => {
    expect(createOrchestrator({} as NodeJS.ProcessEnv)).toBeInstanceOf(MockOrchestrator);
  });
});

describe('Dokploy cpuLimit 单位（v0.29.14 起为 NanoCPU）', () => {
  /**
   * v0.29.14 把 cpuLimit 从核数字符串改成裸 NanoCPU（1 核 = 1e9）。
   * 传错不报错、只让容器被饿死，所以这条断言 stub 掉 fetch，直接看
   * setLimits 发出去的 payload。
   */
  function stubFetch() {
    const calls: { url: string; body: any }[] = [];
    const orig = globalThis.fetch;
    globalThis.fetch = (async (url: string, init: any) => {
      calls.push({ url, body: JSON.parse(init.body) });
      return { ok: true, status: 200, text: async () => 'true' } as Response;
    }) as typeof fetch;
    return { calls, restore: () => { globalThis.fetch = orig; } };
  }

  it('0.5 核发成 500000000 纳核，不是 "0.5"', async () => {
    const { calls, restore } = stubFetch();
    try {
      const o = new DokployOrchestrator({ baseUrl: 'http://dok', token: 't' });
      await o.setLimits({ id: 'app1', urlPath: '/x' }, { cpu: 0.5, memoryMb: 512 });
      const body = calls.find((c) => c.url.endsWith('/application.update'))!.body;
      expect(body.cpuLimit).toBe('500000000');
      // 内存这次没变，仍是字节数
      expect(body.memoryLimit).toBe(String(512 * 1024 * 1024));
    } finally {
      restore();
    }
  });

  it('2 核 → 2000000000，与库里实测的 2 核应用一致', async () => {
    const { calls, restore } = stubFetch();
    try {
      const o = new DokployOrchestrator({ baseUrl: 'http://dok', token: 't' });
      await o.setLimits({ id: 'app2', urlPath: '/x' }, { cpu: 2, memoryMb: 1024 });
      expect(calls[0]!.body.cpuLimit).toBe('2000000000');
    } finally {
      restore();
    }
  });

  it('createBackendApp 把策略限额写进 Dokploy，而非默认值', async () => {
    // stub 掉整条链：project.all → application.create → application.update，
    // 只断言最后写限额那一步的 payload 来自 spec.limits。
    const calls: { url: string; body: any }[] = [];
    const orig = globalThis.fetch;
    globalThis.fetch = (async (url: string, init: any) => {
      const u = String(url);
      if (!init?.body) {
        calls.push({ url: u, body: null });
        const json = u.endsWith('/project.all')
          ? [{ name: 'ispace-backends', environments: [{ environmentId: 'env1' }] }]
          : {};
        return { ok: true, status: 200, json: async () => json, text: async () => JSON.stringify(json) } as Response;
      }
      const body = JSON.parse(init.body);
      calls.push({ url: u, body });
      const json = u.endsWith('/application.create')
        ? { applicationId: 'app9', appName: 'ispace-lixiao-api-xyz' }
        : true;
      return { ok: true, status: 200, json: async () => json, text: async () => JSON.stringify(json) } as Response;
    }) as typeof fetch;
    try {
      const o = new DokployOrchestrator({ baseUrl: 'http://dok', token: 't' });
      const ref = await o.createBackendApp({
        username: 'lixiao',
        name: 'api',
        limits: { cpu: 4, memoryMb: 8192 },
      });
      const update = calls.find((c) => c.url.endsWith('/application.update'))!;
      expect(update.body).toMatchObject({
        applicationId: 'app9',
        cpuLimit: '4000000000',
        memoryLimit: String(8192 * 1024 * 1024),
      });
      // Dokploy 返回的名字要原样带回，/svc 代理靠它直连容器
      expect(ref.containerName).toBe('ispace-lixiao-api-xyz');
    } finally {
      globalThis.fetch = orig;
    }
  });
});
