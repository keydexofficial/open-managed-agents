import { expect, test } from 'bun:test';
import { createElement } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { productIcons } from '../icons/product-icons';
import { consoleNavigation, sortedResourceNavigation } from './navigation';
import { navigationHref, isActivePath } from './navigation-paths';
import {
  isSettingsPath,
  settingsItem,
  settingScope,
  settingsGroups,
  visibleSettingsGroups,
} from './settings-navigation';

const account = {
  uuid: 'a',
  email_address: 'a@example.com',
  effectiveOrganizationUuid: 'org',
  permissions: ['organization:manage', 'members:manage'],
};

test('settings only expose operations and personal preferences', () => {
  expect(visibleSettingsGroups(account, 'org').map((group) => group.id)).toEqual(['operations', 'personal']);
});

test('workspace resources do not match the organization workspace directory', () => {
  for (const resource of ['webhooks', 'mcp-tunnels']) {
    expect(isSettingsPath(`/settings/workspaces/w/${resource}`)).toBe(false);
    expect(isSettingsPath(`/settings/workspaces/w/${resource}/resource`)).toBe(false);
  }
  expect(isSettingsPath('/settings/workspaces')).toBe(false);
  expect(isSettingsPath('/settings/workspaces/w/keys')).toBe(false);
  expect(isSettingsPath('/workspaces/w/observability')).toBe(false);
  expect(isSettingsPath('/settings/workspaces/w/telemetry')).toBe(true);
});

test('settings use operations and personal preferences', () => {
  const groups = visibleSettingsGroups(account, 'org');
  expect(groups.map((group) => group.id)).toEqual(['operations', 'personal']);
  expect(groups[0].children.map((item) => item.href)).toEqual(['/observability', '/settings/telemetry']);
  expect(groups[1].children.map((item) => item.href)).toEqual(['/settings/appearance']);
  const resources = consoleNavigation.find((item) => item.type === 'group');
  expect(resources?.type === 'group' && resources.children.map((item) => item.href)).toEqual([
    '/files',
    '/skills',
    '/channels',
    '/identities',
    '/memory-stores',
    '/credential-vaults',
    '/mcp-servers',
    '/mcp-tunnels',
    '/webhooks',
  ]);
});

test('scope labels reflect actual ownership', () => {
  expect(settingScope('/settings/telemetry')).toBe('organization');
  expect(settingScope('/settings/workspaces/w/telemetry')).toBe('organization');
  expect(settingScope('/usage')).toBe('organization');
  expect(settingScope('/settings/appearance')).toBe('personal');
  expect(settingScope('/settings/workspaces/w/webhooks')).toBe('workspace');
});

test('each navigation group and module has a distinct icon shape', () => {
  const entries = [...consoleNavigation, ...settingsGroups].flatMap((item) =>
    item.type === 'group' ? [item, ...item.children] : [item],
  );
  const icons = [...entries.map((item) => item.icon), productIcons.settings];
  const shapes = icons.map((Icon) => {
    expect(Icon).toBeTruthy();
    return renderToStaticMarkup(createElement(Icon!)).replace(/<svg[^>]*>|<\/svg>/g, '');
  });
  expect(new Set(shapes).size).toBe(shapes.length);
});

test('retains channel navigation after consolidating workspace paths', () => {
  expect(consoleNavigation.some((item) => item.type === 'link' && item.href === '/channels')).toBe(false);
  expect(navigationHref('/channels', 'team')).toBe('/workspaces/team/channels');
  expect(isActivePath('/workspaces/team/channels/agent/channel', '/channels')).toBe(true);
  expect(isActivePath('/workspaces/default/channels', '/channels')).toBe(true);
  expect(isActivePath('/workspaces/team/channels-other', '/channels')).toBe(false);
});

test('retains evaluation navigation on the workspace path', () => {
  expect(consoleNavigation.some((item) => item.type === 'link' && item.href === '/evaluations')).toBe(true);
  const environmentsIndex = consoleNavigation.findIndex(
    (item) => item.type === 'link' && item.href === '/environments',
  );
  expect(environmentsIndex).toBeGreaterThanOrEqual(0);
  expect(consoleNavigation[environmentsIndex + 1]).toMatchObject({ type: 'link', href: '/evaluations' });
  expect(navigationHref('/evaluations', 'team')).toBe('/workspaces/team/evaluations');
  expect(isActivePath('/workspaces/team/evaluations', '/evaluations')).toBe(true);
  expect(isActivePath('/workspaces/team/evaluations/datasets/ds', '/evaluations')).toBe(true);
  expect(isActivePath('/workspaces/team/evaluations-other', '/evaluations')).toBe(false);
});

test('legacy workspace telemetry uses organization settings before redirecting', () => {
  const path = '/settings/workspaces/workspace-b/telemetry';
  expect(isSettingsPath(path)).toBe(true);
  expect(settingsItem(path)?.href).toBe('/settings/telemetry');
  expect(settingsItem(path)?.group.id).toBe('operations');
  expect(settingScope(path)).toBe('organization');
});

test.each(['/settings/billing', '/billing', '/settings/limits', '/settings/service-accounts'])(
  'removed legacy settings path %s is not a settings page',
  (path) => {
    expect(isSettingsPath(path)).toBe(false);
  },
);

test.each(['en', 'zh-CN'])('channels follows skills in the %s resource navigation', (locale) => {
  const resources = consoleNavigation.find((item) => item.type === 'group');
  expect(resources?.type).toBe('group');
  if (!resources || resources.type !== 'group') throw new Error('Missing resource navigation');
  const items = sortedResourceNavigation(resources.children, locale);
  const skills = items.findIndex((item) => item.href === '/skills');
  expect(items[skills + 1].href).toBe('/channels');
  expect(items[skills + 1].icon).toBe(productIcons.channels);
});
