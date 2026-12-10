import { afterEach, expect, mock, test } from 'bun:test';
import { StrictMode } from 'react';
import { renderPlatformAdmin as render } from '../../test/platform-admin';
import { resetTestDom, setTestViewport } from '../../test/setup';
import {
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
  RouterProvider,
} from '@tanstack/react-router';
import { AuthContext } from '../../shared/auth/context';
import { PlatformAdminLayout } from './PlatformAdminLayout';
import { OrganizationDetailPage } from './OrganizationDetailPage';

const { act, cleanup, screen, fireEvent, waitFor } = await import('@testing-library/react');
const originalFetch = globalThis.fetch;
afterEach(() => {
  cleanup();
  globalThis.fetch = originalFetch;
});

function mount(entry = '/platform-admin', locale: 'en' | 'zh-CN' = 'zh-CN') {
  resetTestDom('https://oma.duck.ai/platform-admin');
  setTestViewport(1280, 900);
  Object.assign(globalThis, { scrollTo: () => {} });
  const root = createRootRoute();
  const admin = createRoute({ getParentRoute: () => root, path: '/platform-admin', component: PlatformAdminLayout });
  const index = createRoute({ getParentRoute: () => admin, path: '/', component: () => <h1>受保护组织目录</h1> });
  const detail = createRoute({
    getParentRoute: () => admin,
    path: 'organizations/$organizationUuid',
    component: OrganizationDetailPage,
  });
  const login = createRoute({ getParentRoute: () => root, path: '/login', component: () => <h1>登录页面</h1> });
  const dashboard = createRoute({ getParentRoute: () => root, path: '/dashboard', component: () => <h1>应用首页</h1> });
  const router = createRouter({
    routeTree: root.addChildren([admin.addChildren([index, detail]), login, dashboard]),
    history: createMemoryHistory({ initialEntries: [entry] }),
  });
  render(
    <StrictMode>
      <AuthContext.Provider
        value={{
          status: 'authenticated',
          account: { uuid: 'operator', email_address: 'operator@example.com', memberships: [] },
          refresh: async () => undefined,
          logout: async () => {},
        }}
      >
        <RouterProvider router={router} />
      </AuthContext.Provider>
    </StrictMode>,
    locale,
  );
  return router;
}

test('后台拒绝授权时不渲染组织目录，也不跳转登录', async () => {
  globalThis.fetch = mock(async () =>
    Response.json({ error: { code: 'platform_access_denied' } }, { status: 403 }),
  ) as typeof fetch;
  const router = mount();
  expect((await screen.findByRole('alert')).textContent).toContain('当前账号无后台权限');
  expect(screen.queryByText('受保护组织目录')).toBeNull();
  expect(router.state.location.pathname).toBe('/platform-admin');
});

test('后台会话失效时跳转登录并保留后台返回地址', async () => {
  globalThis.fetch = mock(async () =>
    Response.json({ error: { code: 'unauthenticated' } }, { status: 401 }),
  ) as typeof fetch;
  const router = mount('/platform-admin/organizations/target');
  expect(await screen.findByText('登录页面')).toBeTruthy();
  expect(screen.queryByText('受保护组织目录')).toBeNull();
  expect(router.state.location.search).toEqual({ returnTo: '/platform-admin/organizations/target' });
});

test('严格模式重挂载后可重试授权故障并显示只读后台导航', async () => {
  let failed = true;
  globalThis.fetch = mock(async () =>
    failed
      ? Response.json({ error: { code: 'unavailable' } }, { status: 503 })
      : Response.json({
          account: { uuid: 'operator', email: 'operator@example.com', name: '' },
          platform_access: { role: 'super_admin', permissions: ['platform:access'] },
          csrf_token: 'verified-csrf',
        }),
  ) as typeof fetch;
  mount();
  expect((await screen.findByRole('alert')).textContent).toContain('管理服务暂不可用');
  expect(screen.queryByText('受保护组织目录')).toBeNull();
  failed = false;
  fireEvent.click(screen.getByRole('button', { name: '重试' }));
  expect(await screen.findByText('受保护组织目录')).toBeTruthy();
  expect(screen.getByText('operator@example.com')).toBeTruthy();
  expect(screen.getAllByRole('main')).toHaveLength(1);
  expect(screen.getByRole('main').parentElement?.closest('main')).toBeNull();
  expect(screen.getByRole('navigation', { name: '后台导航' })).toBeTruthy();
  expect(screen.getByRole('link', { name: '组织管理' }).getAttribute('aria-current')).toBe('page');
  expect(screen.queryByRole('link', { name: '超级管理员' })).toBeNull();
  expect(screen.queryByRole('link', { name: '审计记录' })).toBeNull();
  expect(screen.getByText('超管后台')).toBeTruthy();
  expect(screen.queryByRole('link', { name: '超管后台' })).toBeNull();
  expect(screen.queryByRole('button', { name: '收起', exact: true })).toBeNull();
  expect(screen.getByRole('link', { name: '系统技能' })).toBeTruthy();
  await act(async () => setTestViewport(950, 850));
  expect(document.querySelector('[data-slot="sidebar"]')?.getAttribute('data-state')).toBe('collapsed');
  expect(screen.getByRole('link', { name: '组织管理' }).getAttribute('aria-current')).toBe('page');
  expect(screen.queryByRole('link', { name: '超级管理员' })).toBeNull();
  expect(screen.getByRole('link', { name: '返回工作台' })).toBeTruthy();
  await act(async () => setTestViewport(1280, 900));
  expect(document.querySelector('[data-slot="sidebar"]')?.getAttribute('data-state')).toBe('expanded');
  expect(screen.getByText('operator@example.com')).toBeTruthy();
});

test('组织详情只展示只读概览并保留进入组织入口', async () => {
  const requests: string[] = [];
  globalThis.fetch = mock(async (url: RequestInfo | URL) => {
    const path = String(url);
    requests.push(path);
    if (path.endsWith('/bootstrap'))
      return Response.json({
        account: { uuid: 'operator', email: 'operator@example.com', name: '' },
        platform_access: { role: 'super_admin', permissions: ['platform:access'] },
        csrf_token: 'verified-csrf',
      });
    return Response.json({
      uuid: 'target',
      name: '目标组织',
      version: 1,
      admin_count: 1,
      member_count: 2,
      workspace_count: 1,
      website: 'https://example.com',
      industry: 'Software',
      created_at: '',
    });
  }) as unknown as typeof fetch;
  mount('/platform-admin/organizations/target');
  expect(await screen.findByRole('heading', { name: '目标组织' })).toBeTruthy();
  expect(screen.getByRole('button', { name: '进入组织工作台' })).toBeTruthy();
  expect(screen.getByText('https://example.com')).toBeTruthy();
  expect(screen.getByText('Software')).toBeTruthy();
  expect(screen.queryByRole('link', { name: '组织成员' })).toBeNull();
  expect(screen.queryByRole('link', { name: '工作区' })).toBeNull();
  expect(screen.queryByRole('link', { name: '成员邀请' })).toBeNull();
  expect(screen.queryByRole('button', { name: '编辑资料' })).toBeNull();
  expect(
    requests.some((path) => path.includes('/members') || path.includes('/workspaces') || path.includes('/invitations')),
  ).toBe(false);

  fireEvent.click(screen.getByRole('link', { name: '返回组织列表' }));
  expect(await screen.findByText('受保护组织目录')).toBeTruthy();
  expect(screen.getByRole('link', { name: '系统技能' })).toBeTruthy();
  expect(screen.queryByRole('link', { name: '超级管理员' })).toBeNull();
});

for (const [locale, label] of [
  ['en', 'Organizations'],
  ['zh-CN', '组织管理'],
] as const) {
  test(`后台沿用 ${locale} 语言偏好且不提供临时切换入口`, async () => {
    globalThis.fetch = mock(async () =>
      Response.json({
        account: { uuid: 'operator', email: 'operator@example.com', name: '' },
        platform_access: { role: 'super_admin', permissions: ['platform:access'] },
        csrf_token: 'verified-csrf',
      }),
    ) as typeof fetch;
    mount('/platform-admin', locale);
    expect(await screen.findByRole('link', { name: label })).toBeTruthy();
    expect(screen.queryByRole('combobox', { name: /Language|语言/ })).toBeNull();
    expect(document.documentElement.lang).toBe(locale);
    const brand = screen.getByRole('link', { name: 'Open Managed Agents' });
    expect(brand.getAttribute('href')).toBe('/dashboard');
    fireEvent.click(brand);
    expect(await screen.findByRole('heading', { name: '应用首页' })).toBeTruthy();
  });
}

test('super admin topbar searches organization names and IDs through the platform client', async () => {
  const requests: string[] = [];
  globalThis.fetch = mock(async (url: RequestInfo | URL) => {
    const path = String(url);
    requests.push(path);
    if (path.endsWith('/bootstrap'))
      return Response.json({
        account: { uuid: 'operator', email: 'operator@example.com', name: '' },
        platform_access: {
          role: 'super_admin',
          permissions: ['platform:access', 'platform:organizations:read', 'platform:skills:manage'],
        },
        csrf_token: 'verified-csrf',
      });
    if (path.startsWith('/api/platform-admin/organizations?'))
      return Response.json({ data: [{ uuid: 'organization-target', name: 'Research team' }], next_cursor: '' });
    return Response.json({});
  }) as typeof fetch;
  mount('/platform-admin', 'en');
  fireEvent.click(await screen.findByRole('button', { name: /Search super admin/ }));
  expect(screen.getByRole('option', { name: /System skills/ })).toBeTruthy();
  expect(screen.queryByRole('option', { name: /Super administrators/ })).toBeNull();
  expect(screen.queryByRole('option', { name: /API keys/ })).toBeNull();
  fireEvent.change(screen.getByRole('combobox'), { target: { value: 'Research' } });
  expect(await screen.findByRole('option', { name: /Research team/ })).toBeTruthy();
  expect(requests.some((path) => path.includes('/organizations?query=Research'))).toBe(true);
  fireEvent.change(screen.getByRole('combobox'), { target: { value: 'organization-target' } });
  await waitFor(() => expect(requests.some((path) => path.includes('query=organization-target'))).toBe(true));
  expect(await screen.findByRole('option', { name: /Research team/ })).toBeTruthy();
  expect(requests.every((path) => path.startsWith('/api/platform-admin/'))).toBe(true);
  fireEvent.keyDown(screen.getByRole('combobox'), { key: 'Escape' });
  await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
});
