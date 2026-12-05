-- =============================================================================
-- Stage 3 setup: what Snowflake needs before dbt can run
-- Run in Snowsight as ACCOUNTADMIN, one section at a time.
-- Placeholders: <YOUR_ROLE>, <YOUR_WH>, <GITHUB_USER>
--
-- Part A is for tonight (workspace + Git). Part B is only for CI (goal 5).
-- =============================================================================
USE ROLE ACCOUNTADMIN;


-- -----------------------------------------------------------------------------
-- A1. A home for the dbt project objects and the GitHub secret.
--     dbt creates its OWN output schemas (DBT_DEV_STG, DBT_DEV_MARTS, ...) the
--     first time it builds, as long as the role can CREATE SCHEMA on AMFI_NAV.
-- -----------------------------------------------------------------------------
CREATE SCHEMA IF NOT EXISTS AMFI_NAV.DBT_PROJECTS;   -- dbt project objects live here
CREATE SCHEMA IF NOT EXISTS AMFI_NAV.INTEGRATIONS;   -- secrets live here


-- -----------------------------------------------------------------------------
-- A2. Let Snowflake talk to GitHub.
--     The workspace needs a GitHub token to PUSH. Without one, a workspace on a
--     public repo can pull but never commit back.
--     Make a fine-grained GitHub token: Settings > Developer settings >
--     Fine-grained tokens > only your pipeline repo > Contents: Read and write.
--     TYPE THE TOKEN HERE IN SNOWSIGHT ONLY. Never commit this file with it filled in.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE SECRET AMFI_NAV.INTEGRATIONS.GITHUB_PAT
  TYPE = PASSWORD
  USERNAME = '<GITHUB_USER>'
  PASSWORD = '<paste token here, then delete it from this tab>';

CREATE OR REPLACE API INTEGRATION GITHUB_API_INTEGRATION
  API_PROVIDER = git_https_api
  API_ALLOWED_PREFIXES = ('https://github.com/<GITHUB_USER>')
  ALLOWED_AUTHENTICATION_SECRETS = (AMFI_NAV.INTEGRATIONS.GITHUB_PAT)
  ENABLED = TRUE;

-- Skip these three if <YOUR_ROLE> is ACCOUNTADMIN.
GRANT USAGE ON INTEGRATION GITHUB_API_INTEGRATION    TO ROLE <YOUR_ROLE>;
GRANT USAGE ON SCHEMA AMFI_NAV.INTEGRATIONS          TO ROLE <YOUR_ROLE>;
GRANT USAGE ON SECRET AMFI_NAV.INTEGRATIONS.GITHUB_PAT TO ROLE <YOUR_ROLE>;

-- Now, in Snowsight: Projects > Workspaces > (workspace menu) > From Git repository.
--   URL: https://github.com/<GITHUB_USER>/<repo>.git
--   API integration: GITHUB_API_INTEGRATION
--   Personal access token, secret: AMFI_NAV.INTEGRATIONS.GITHUB_PAT
-- Open the dbt/ folder, pick target "dev", run Build.


-- =============================================================================
-- PART B: CI only (goal 5). Skip until A works and `dbt build` is green.
-- =============================================================================

-- B1. A role that can do only what CI needs.
CREATE ROLE IF NOT EXISTS DBT_CI_ROLE;
GRANT ROLE DBT_CI_ROLE TO ROLE SYSADMIN;                    -- keep the role tree tidy

GRANT USAGE ON WAREHOUSE <YOUR_WH>                          TO ROLE DBT_CI_ROLE;
GRANT USAGE ON DATABASE AMFI_NAV                            TO ROLE DBT_CI_ROLE;
GRANT CREATE SCHEMA ON DATABASE AMFI_NAV                    TO ROLE DBT_CI_ROLE;  -- for DBT_CI_STG / DBT_CI_MARTS
GRANT USAGE ON SCHEMA AMFI_NAV.STAGING                      TO ROLE DBT_CI_ROLE;
GRANT SELECT ON TABLE AMFI_NAV.STAGING.NAV_PARSED           TO ROLE DBT_CI_ROLE;  -- read the source, nothing else
GRANT USAGE ON SCHEMA AMFI_NAV.DBT_PROJECTS                 TO ROLE DBT_CI_ROLE;
GRANT CREATE DBT PROJECT ON SCHEMA AMFI_NAV.DBT_PROJECTS    TO ROLE DBT_CI_ROLE;
GRANT CREATE STAGE ON SCHEMA AMFI_NAV.DBT_PROJECTS          TO ROLE DBT_CI_ROLE;  -- deploy uploads files via a temp stage


-- B2. A service user that signs in with a key pair, not a password.
--     On your laptop (Git Bash / WSL):
--       openssl genrsa 2048 | openssl pkcs8 -topk8 -inform PEM -out ci_key.p8 -nocrypt
--       openssl rsa -in ci_key.p8 -pubout -out ci_key.pub
--     Paste ci_key.pub's body (without the BEGIN/END lines) below.
--     ci_key.p8 (the PRIVATE key, whole file incl. BEGIN/END) goes into the GitHub
--     secret SNOWFLAKE_CI_PRIVATE_KEY. Then delete both files from your laptop.
CREATE USER IF NOT EXISTS GITHUB_CI_USER
  TYPE = SERVICE
  DEFAULT_ROLE = DBT_CI_ROLE
  DEFAULT_WAREHOUSE = <YOUR_WH>
  RSA_PUBLIC_KEY = '<public key body>'
  COMMENT = 'GitHub Actions: deploys and tests the dbt project on pull requests';

GRANT ROLE DBT_CI_ROLE TO USER GITHUB_CI_USER;

-- B3. GitHub repo > Settings > Secrets and variables > Actions:
--   Secrets:   SNOWFLAKE_ACCOUNT          (orgname-accountname, e.g. ABCDEFG-XY12345)
--              SNOWFLAKE_CI_USER          (GITHUB_CI_USER)
--              SNOWFLAKE_CI_PRIVATE_KEY   (contents of ci_key.p8)
--   Variables: SNOWFLAKE_WAREHOUSE        (<YOUR_WH>)
-- If your account has a network policy, it must allow GitHub's runners in.
