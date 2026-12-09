/** Secure password policy (spec §10): 10+ characters with at least one letter and one number.
 * The Edge Functions apply the same rule (supabase/functions/_shared/dealer/tempPassword.ts). */
export function passwordProblem(pw: string): string | null {
  if (pw.length < 10) return "Use at least 10 characters.";
  if (pw.length > 72) return "Use at most 72 characters.";
  if (!/[A-Za-z]/.test(pw) || !/\d/.test(pw)) return "Include at least one letter and one number.";
  return null;
}
