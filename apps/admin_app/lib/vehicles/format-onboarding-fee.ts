// Client-safe formatter, kept apart from onboarding-fees.ts (which imports the
// server-only Supabase client) so client components can import it.
export const formatOnboardingFeeZar = (cents: number) =>
  new Intl.NumberFormat('en-ZA', { style: 'currency', currency: 'ZAR' }).format(cents / 100);
