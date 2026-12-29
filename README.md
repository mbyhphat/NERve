# <img src="web/public/nerve.svg" width="225" alt="NERve">

**NERve is a web app for teams that label and review text for named entity recognition (NER).** Reviewers mark where entities such as people, organizations, and locations appear in text and check that each one has the right label.

## How it works

1. **Import** a JSON dataset with or without existing annotations.
2. **Assign** samples to reviewers and track their progress.
3. **Review** entity boundaries and labels, compare reviewers’ answers, and resolve disagreements.
4. **Export** the reviewed dataset as JSON for model training.

## Team review features

- **Cross-review** — Assign the same samples to multiple reviewers for independent annotation. Choose how many samples they share and how many reviewers check each one.
- **Second-pass review** — Assign completed samples to another reviewer to confirm or correct the existing labels.
- **Blind calibration** — Have reviewers label the same text without seeing the original tags, then compare their answers and agree on how to handle tricky cases.
- **Quality control** — Send disagreements and flagged samples to a manager for review. Managers can also audit a random selection of samples.

## Set up Supabase

Use Node.js 22.12 or later and npm. Run all commands from the repository root.

Create a new Supabase project. Replace `YOUR_PROJECT_REF` with its project reference, then apply the [migrations](supabase/migrations) and deploy the invitation function.

```sh
npx supabase login
npx supabase link --project-ref YOUR_PROJECT_REF
npx supabase db push
npx supabase functions deploy invite-member
```

In **Authentication → Users**, create the owner account and copy its UID. Replace `OWNER_UID` below and run this query once in the **SQL Editor**.

```sql
select private.bootstrap_project('OWNER_UID'::uuid, 'NERve');
```

## Run locally

Copy [web/.env.example](web/.env.example) to `web/.env.local`. Set `VITE_SUPABASE_URL` and `VITE_SUPABASE_PUBLISHABLE_KEY` to your project's URL and publishable key.

```sh
npm --prefix web ci
npm --prefix web run dev
```

Open the URL printed by Vite, sign in as the owner, and go to **Imports** to upload a JSON dataset.

## Tests

Run `npm --prefix web run check` to lint, run unit and database tests, build the app, and run end-to-end tests in Google Chrome.
