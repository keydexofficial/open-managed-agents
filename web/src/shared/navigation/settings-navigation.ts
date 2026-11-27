import { productIcons } from '../icons/product-icons';
import type { AuthAccount, OrganizationAccess } from '../auth/api';
import { isActivePath } from './navigation-paths';
import type { NavGroupItem } from './navigation';

export const settingsGroups: (NavGroupItem & { id: string })[] = [
  {
    type: 'group',
    id: 'operations',
    label: 'Operations',
    labelId: 'nav.operations',
    icon: productIcons.usageAndOperations,
    children: [
      {
        href: '/observability',
        label: 'Observability',
        labelId: 'nav.observability',
        icon: productIcons.observability,
      },
      {
        href: '/settings/telemetry',
        label: 'OpenTelemetry',
        labelId: 'nav.telemetry',
        icon: productIcons.telemetry,
      },
    ],
  },
  {
    type: 'group',
    id: 'personal',
    label: 'Personal settings',
    labelId: 'account.personalSettings',
    icon: productIcons.personalSettings,
    children: [
      {
        href: '/settings/appearance',
        label: 'Appearance and language',
        labelId: 'nav.appearanceAndLanguage',
        icon: productIcons.appearance,
      },
    ],
  },
];

export function canAccessSettings(_href: string, _account: AuthAccount | null | undefined, _orgUuid?: string) {
  return true;
}

export function visibleSettingsGroups(account: AuthAccount | null | undefined, orgUuid?: string) {
  return settingsGroups
    .map((group) => ({
      ...group,
      children: group.children.filter((item) => canAccessSettings(item.href, account, orgUuid)),
    }))
    .filter((group) => group.children.length > 0);
}

export function settingsItem(path: string) {
  const canonicalPath = isActivePath(path, '/telemetry') ? '/settings/telemetry' : path;
  return settingsGroups
    .flatMap((group) => group.children.map((item) => ({ ...item, group })))
    .find((item) =>
      item.href.startsWith('/settings/') ? canonicalPath === item.href : isActivePath(canonicalPath, item.href),
    );
}

function isWorkspaceTelemetryPath(path: string) {
  return /^\/settings\/workspaces\/[^/]+\/telemetry(\/|$)/.test(path);
}

export function isSettingsPath(path: string) {
  return (
    path === '/settings/appearance' ||
    path === '/settings/telemetry' ||
    isWorkspaceTelemetryPath(path) ||
    isActivePath(path, '/telemetry')
  );
}

export function settingScope(path: string) {
  if (path === '/settings/appearance') return 'personal';
  if (
    path === '/settings/telemetry' ||
    isWorkspaceTelemetryPath(path) ||
    isActivePath(path, '/telemetry') ||
    path === '/usage' ||
    path.startsWith('/usage/') ||
    path === '/observability' ||
    path.startsWith('/observability/')
  )
    return 'organization';
  return 'workspace';
}

export function currentOrganizationName(
  account: AuthAccount | null | undefined,
  access: OrganizationAccess | null | undefined,
  orgUuid?: string,
) {
  const organizationId = access?.organization.uuid || orgUuid;
  return (
    access?.organization.name ||
    account?.memberships?.find((membership) => membership.organization?.uuid === organizationId)?.organization?.name ||
    organizationId
  );
}
