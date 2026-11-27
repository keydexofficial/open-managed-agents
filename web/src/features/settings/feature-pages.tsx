import { useMemo } from 'react';
import { useI18n, useLocale, localeLabels, type Locale } from '../../shared/i18n';
import { themeModes, useTheme, type ThemeMode } from '../../shared/theme/context';
import { Field, FieldLabel } from '../../shared/ui/field';
import { ResourcePageHeader } from '../../shared/ui/resource-page-header';
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '../../shared/ui/select';

export function AppearanceSettingsPage() {
  const { msg } = useI18n();
  const { locale, setLocale } = useLocale();
  const { mode, setMode } = useTheme();
  const languageOptions = useMemo(
    () => settingsLocaleOptions.map((option) => ({ ...option, label: localeLabels[option.value] })),
    [],
  );
  const themeOptions = useMemo(
    () =>
      themeModes.map((value) => ({
        value,
        label:
          value === 'system'
            ? msg('theme.system', 'System')
            : value === 'light'
              ? msg('theme.light', 'Light')
              : msg('theme.dark', 'Dark'),
      })),
    [msg],
  );

  return (
    <section className="w-full max-w-3xl" data-testid="settings-appearance-page">
      <ResourcePageHeader title={msg('nav.appearance', 'Appearance')} contentGap="content" />
      <div className="max-w-md space-y-6">
        <Field className="gap-2">
          <FieldLabel htmlFor="settings-language">{msg('language.label', 'Language')}</FieldLabel>
          <Select<Locale>
            value={locale}
            items={languageOptions}
            onValueChange={(nextValue) => {
              if (nextValue !== null) {
                setLocale(nextValue);
              }
            }}
          >
            <SelectTrigger id="settings-language" aria-label={msg('language.label', 'Language')} className="w-full">
              <SelectValue />
            </SelectTrigger>
            <SelectContent alignItemWithTrigger={false}>
              {languageOptions.map((option) => (
                <SelectItem key={option.value} value={option.value} label={option.label}>
                  {option.label}
                </SelectItem>
              ))}
            </SelectContent>
          </Select>
        </Field>

        <Field className="gap-2">
          <FieldLabel htmlFor="settings-theme">{msg('theme.label', 'Theme')}</FieldLabel>
          <Select<ThemeMode>
            value={mode}
            items={themeOptions}
            onValueChange={(nextValue) => {
              if (nextValue !== null) {
                setMode(nextValue);
              }
            }}
          >
            <SelectTrigger id="settings-theme" aria-label={msg('theme.label', 'Theme')} className="w-full">
              <SelectValue />
            </SelectTrigger>
            <SelectContent alignItemWithTrigger={false}>
              {themeOptions.map((option) => (
                <SelectItem key={option.value} value={option.value} label={option.label}>
                  {option.label}
                </SelectItem>
              ))}
            </SelectContent>
          </Select>
        </Field>
      </div>
    </section>
  );
}

const settingsLocaleOptions = [
  { value: 'en', label: 'English' },
  { value: 'zh-CN', label: '简体中文' },
] satisfies Array<{ value: Locale; label: string }>;
