import { consoleApi, type ConsoleRequestContext } from '../api/client';

export type AuthAccount = {
  effectiveOrganizationUuid?: string;
  default_organization_uuid?: string;
  permissions?: string[];
  uuid: string;
  tagged_id?: string;
  email_address: string;
  full_name?: string;
  display_name?: string;
  memberships?: AuthMembership[];
};

export type AuthMembership = {
  user_uuid?: string;
  user_id?: string;
  role?: string;
  seat_tier?: string;
  organization?: {
    uuid?: string;
    name?: string;
    settings?: {
      default_workspace_settings?: {
        enable_api_keys?: boolean;
      };
    };
  };
};

export type OrganizationAccess = {
  source: 'organization_member' | 'platform_admin';
  organization: { uuid: string; name: string };
  organization_role: string;
  workspace_role: string;
};

export type BootstrapResponse = {
  organization_access?: OrganizationAccess | null;
  platform_access?: PlatformAccess;
  account: AuthAccount | null;
  csrf_token?: string;
  external_login_url?: string;
};

export type PlatformAccess = { role: string | null; permissions: string[] };

export function fetchBootstrap(context: ConsoleRequestContext = {}) {
  return consoleApi<BootstrapResponse>('/api/bootstrap', { context });
}

export function logout() {
  return consoleApi<{ ok: boolean }>('/api/auth/logout', {
    method: 'POST',
  });
}
