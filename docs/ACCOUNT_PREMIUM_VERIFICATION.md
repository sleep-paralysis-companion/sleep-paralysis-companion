# Account purchases and the first plan screen

The signed-in Supabase user UUID is the StoreKit app account token. The app accepts a verified purchase only for that user. Every sign-in starts a separate service and clears prior checkout state. Signing into a different app account on the same App Store account does not transfer access.

This is StoreKit verification on the device. It requires a matching transaction visible to StoreKit. There is no server subscription ledger or automatic migration of purchases made before account tokens. An active unlinked purchase prompts the user to contact support. Never assign it to the first app account that tries Restore. Review these purchases and the support process before distribution. App Store trial eligibility is separate from the decision to present plans.

The local v14 migration keeps completed profiles completed. A new onboarding save records a pending plan with its completion marker. An interruption before Skip or verified premium resumes the pending plan. Reminder permission requests follow that choice. A free account that has already completed onboarding can open Me → Upgrade to Premium.

## TestFlight checks

Use dedicated test users and one unchanged App Store sandbox account. Keep the app installed and record the build number. Do not delete users or reset existing purchases.

1. Sign into new account A. Complete the questionnaire and schedule. Confirm Choose your plan appears before any reminder prompt. Close and reopen the app at this step. Confirm the page returns.
2. Choose a plan and review it. Confirm the test purchase only on the final step. Verify the plan in Me.
3. Log out and sign in as new account B. Complete setup. Confirm the same plan page is visible. Select Restore. It should explain the account mismatch, stay free and allow Skip. Verify Free Plan in Me.
4. Repeat onboarding with new account C. Skip, relaunch and verify Home. Return to A and confirm its premium access. Verify B and C never see A's data.
5. Check a renewal and a refund under A. Test an older purchase without an app account token separately. It should direct the owner to support.
6. Import a short, nonpersonal M4A from Files during setup and play it back. Repeat from an external file provider, including an unavailable file. Verify the error is recoverable. Save the schedule twice rapidly and confirm only one entry. Scroll Alarm History and verify both top controls stay below the status bar.
