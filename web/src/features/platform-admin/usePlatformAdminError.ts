import { useI18n } from '../../shared/i18n';
import type { ApiError } from '../../shared/api/client';

export function usePlatformAdminError() {
  const { msg } = useI18n();
  const messages: Record<string, string> = {
    oauth_provider_name_conflict: msg(
      'platformAdmin.errors.oauthProviderNameConflict',
      'An OAuth client with this name already exists.',
    ),
    oauth_provider_version_conflict: msg(
      'platformAdmin.errors.oauthProviderVersionConflict',
      'The provider changed. Close and reopen this form.',
    ),
    platform_oauth_provider_unavailable: msg(
      'platformAdmin.errors.oauthProviderUnavailable',
      'OAuth client decryption is unavailable. Try again later.',
    ),
    invalid_request: msg('platformAdmin.errors.invalidRequest', 'Check the form values and try again.'),
    not_found: msg('platformAdmin.errors.notFound', 'The requested resource was not found.'),
    platform_access_denied: msg(
      'platformAdmin.errors.denied',
      'Only super administrators can access platform administration.',
    ),
    verified_login_required: msg(
      'platformAdmin.errors.verifiedLogin',
      'Sign in again with an email verification code.',
    ),
    invalid_csrf: msg('platformAdmin.errors.csrf', 'Request verification failed. Refresh the page.'),
    unauthenticated: msg('platformAdmin.errors.unauthenticated', 'Please sign in again.'),
    unavailable: msg('platformAdmin.errors.unavailable', 'Platform administration is temporarily unavailable.'),
  };
  return (error: unknown) =>
    messages[(error as ApiError)?.code ?? ''] ??
    msg('platformAdmin.errors.requestFailed', 'The request failed. Please try again.');
}
