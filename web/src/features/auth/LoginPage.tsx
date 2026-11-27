import { BrandLogo } from '@/shared/brand/BrandLogo';
import { useNavigate } from '@tanstack/react-router';
import { useEffect, useMemo } from 'react';
import { ButtonLink } from '@/shared/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/shared/ui/card';
import { useAuth } from '../../shared/auth/context';
import { returnToFromSearch } from '../../shared/auth/redirects';
import { useI18n } from '../../shared/i18n';

export function LoginPage() {
  const { status, externalLoginURL } = useAuth();
  const navigate = useNavigate();
  const returnTo = useMemo(() => returnToFromSearch(window.location.search), []);
  const localLogin = useMemo(() => new URLSearchParams(window.location.search).get('local') === '1', []);
  const { msg } = useI18n();

  useEffect(() => {
    if (status === 'authenticated') {
      void navigate({ href: returnTo, replace: true });
    }
  }, [navigate, returnTo, status]);

  useEffect(() => {
    if (status === 'anonymous' && externalLoginURL && !localLogin) {
      window.location.assign(externalLoginURL);
    }
  }, [externalLoginURL, localLogin, status]);

  return (
    <main className="grid min-h-screen place-items-center bg-background p-6 text-foreground">
      <section className="w-full max-w-[420px]">
        <div className="mb-8 flex justify-center">
          <BrandLogo />
        </div>
        <Card>
          <CardHeader className="space-y-2">
            <CardTitle className="text-2xl font-medium leading-8">{msg('auth.login.signIn', 'Sign in')}</CardTitle>
            <CardDescription>
              {externalLoginURL
                ? msg('auth.login.redirecting', 'Redirecting to LangRouter…')
                : msg('auth.login.managedByLangRouter', 'Sign-in is managed by LangRouter.')}
            </CardDescription>
          </CardHeader>
          <CardContent className="space-y-4 text-sm text-muted-foreground">
            {externalLoginURL ? (
              <ButtonLink href={externalLoginURL} className="w-full">
                {msg('auth.login.continueWithLangRouter', 'Continue with LangRouter')}
              </ButtonLink>
            ) : (
              <p>
                {msg(
                  'auth.login.configureExternalIntegration',
                  'Configure external_integration.login_url to enable LangRouter sign-in.',
                )}
              </p>
            )}
          </CardContent>
        </Card>
      </section>
    </main>
  );
}
