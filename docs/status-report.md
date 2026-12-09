<!--
Maintainer note. The Markdown preview hides this comment, so copying from the preview
leaves it out of the email. Copy from the preview, not the raw text, so headings and
bullets paste into Outlook as formatting.
Update the "As of" date and every section whenever the README's Status table or
CHANGELOG.md changes.
-->

**Subject:** Claude Code Gateway on AWS: status as of December 9, 2026

# Claude Code Gateway on AWS: status update

**As of:** Wednesday, December 9, 2026
**Project lead:** Matt Rogers
**Built with:** Kiro, an AI coding assistant

## Summary

ODOT's Claude Code gateway was built in Google Cloud, but developers can't use it yet. Claude Code only connects to a gateway at a private network address, and the state network has no private connection to Google Cloud. OIT expects that connection to take months.

I'm moving the gateway to our AWS account, DOT-Web-Internal, which already has a private connection to the state network. The gateway still uses Claude through Google Cloud, so the model provider stays the same.

The plan is done, and all of the infrastructure is written as code and tested. The network, security certificates, load balancers, and DNS names are already live in AWS. The gateway can't be deployed until DOT Netops fixes outbound internet access for our network and the GCP team finishes the Google side of the setup.

I've done this work with Kiro, an AI coding assistant. The last section describes what Kiro did.

## What's done

### Planning (November 9 to 23)

- Wrote and reviewed the requirements, a design with 11 recorded decisions, and a 21-task build plan. Every requirement is written so it can be tested, and an automated check confirms each one has a task.
- Surveyed the AWS account and the shared state network without changing anything. The survey answered most of our network questions, so we didn't have to wait on other teams for them.
- Drew the network diagram.
- Recorded these decisions:
  - There are two environments: Production for all developers, and Development for the platform team and testers.
  - Production must be restored within 1 hour after a failure.
  - No log stores prompt or response content.
  - Requests are processed in the US only, and only Claude 4.7 and later models are offered.
  - Amazon Bedrock is the backup if Google Cloud fails, and a single setting turns it off.

### Built in AWS (November 23 to December 8)

- **November 23:** Turned on AWS outbound identity federation. This lets the gateway prove its identity to Google Cloud with short-lived tokens, so no Google keys are stored anywhere.
- **November 24:** Built the shared foundation: storage for the infrastructure's state, and container image repositories with vulnerability scanning.
- **November 24:** Built our own private network across two Availability Zones (separate AWS data centers) and connected it to DOT Netops' shared network hub (the Transit Gateway).
- **November 27:** Built and published the token-refresher image, a small helper container that keeps the gateway's Google credentials current. Its vulnerability scan found nothing.
- **December 3:** Created both environments' security certificates and the load balancers developers will connect to. AWS renews the certificates automatically.
- **December 3:** Created the DNS records. `claude-gateway.internal.dot.state.oh.us` and `claude-gateway-dev.internal.dot.state.oh.us` now resolve on the state network, and HTTPS to both works from a state workstation. Both return "503 Service Unavailable" until the gateway itself is deployed behind them.
- **December 8:** Got the Amazon Bedrock backup ready. Seven of the ten Claude models we can offer each answered a test request through Bedrock, so the backup can serve them. A policy set for the whole AWS organization our account belongs to blocks the other three, the Fable models. If the GCP build's model list includes Fable, I'll ask the organization's administrators to allow it before go-live, so the backup covers every model developers can use. Otherwise nothing more is needed.
- **December 8:** Answered the question about the load balancers' zones. Both load balancers are set up for two Availability Zones, but AWS had placed each one in only one zone. A short test showed that AWS adds a zone within a minute once a server is registered there behind the load balancer, and a state workstation reached Development's load balancer in the second zone. AWS then removed that zone again about two hours after the test server was removed, so a zone stays set up only while servers run in it. Production's load balancer will get its second zone when its servers start, and the environment check confirms it. No AWS Support case is needed.

### Written and tested, ready to deploy

- All the other resources each environment needs, written as Terraform code: the PostgreSQL database, the container service with autoscaling, encryption keys, secret storage, permissions, alarms with email alerts, and a dashboard. Production and Development use the same code and differ only in name and size.
- A promotion script that keeps any image with Critical or High vulnerabilities out of Production.
- A network check that tests the whole network path and reports which part of the Netops request is still missing. This check found the current blocker.
- **December 3:** An environment check that confirms a deployed environment works from a state workstation. It checks that the gateway's name resolves only to private addresses, that the security certificate is Amazon's and trusted, and that the gateway is running with the right settings and can write to its database. A certificate replaced by Netskope's would fail. It also checks that Amazon Bedrock's prompt logging is off, and that the right number of servers and database copies are running. It shares its common code with the network check. Run today, both environments pass the name, certificate, and logging checks, and fail the rest because the gateway isn't deployed yet.
- **December 8:** Added a check to the environment check that Production's load balancer answers in both zones, with the trusted certificate in each. That's what lets Production keep running if one zone fails, and AWS doesn't set it up until servers register in each zone. Run today, Production fails it as expected, with only one zone answering so far.
- **December 8:** A check for the GCP build's managed settings, written before the file arrives. That file decides which Claude models and settings each group of developers gets. The check confirms that every model is Claude 4.7 or later, and that a default policy covering every developer comes last, where it can't override the group rules. It also confirms that a default policy I add grants nothing beyond what developers already get. To tell which policies came from the GCP build, an unchanged copy of its file is kept beside ours. When the file arrives, the check will show exactly what needs changing.
- **December 9:** The gateway's container image and its build, written without waiting for the GCP build's Dockerfile. The build downloads the Claude Code program from Anthropic and confirms it's genuine with Anthropic's digital signature before using it, and refuses anything that doesn't match. I proved it with a test build of the current stable Claude Code release, and the finished image passed its checks: it runs without administrator rights, on a read-only file system, and carries no configuration. Publishing it waits only for the GCP team to confirm which Claude Code version their build uses.
- **December 9:** A check of the keyless sign-in from AWS to Google Cloud, written before the Google side exists. It runs one short-lived server in our network that walks the gateway's path to Claude by hand. The server gets a token from AWS, confirms AWS refuses it one meant for the other environment, trades the token with Google for access, and makes a free call to Claude on Google Cloud in the US. It reports which step fails, in Google's own words, and never records a token. It runs once Netops fixes internet access and the GCP team finishes their setup. Until then, it stops before changing anything and lists what it's waiting for.
- **December 9:** An alert that keeps Production's load balancer in both zones. AWS removes a zone from the load balancer about two hours after its last server there is gone, and then losing the other zone would take the service down. AWS normally moves a server back into an empty zone on its own, but if either zone goes 15 minutes without a working server, I now get a warning, well before the zone would be removed.
- **December 9:** Two more checks, written ahead of the environments they test. The first sends each Claude model one short request through the Amazon Bedrock backup, to confirm the backup can serve every model developers will get. I ran it today on the models that answered yesterday. Six answered, but Haiku 5.5 is now refused: the AWS organization's private marketplace, which controls which paid products accounts may subscribe to, no longer allows its subscription. If the GCP build's model list includes Haiku 5.5 or a Fable model, I'll ask the organization's administrators to allow it before go-live, together in one request. The second check confirms that neither environment's servers can reach the other environment's database, in both directions. It runs once Production is deployed. Both checks share their server-starting code with the sign-in check, so it lives in one place.
- Handoff documents for the GCP team, the identity provider administrators, DOT Netops, and DNS. Each one has the exact values and steps that team needs.
- **December 3:** The developer setup guide and the operations runbook. The guide covers the Claude Code version, the settings file that points Claude Code at the gateway, each environment's certificate fingerprint, proxies, and Netskope. ODOT hasn't decided how to deliver that settings file to machines, so for now it's copied by hand, and testers get their own copy that points at Development. The runbook covers releases, Production change control, upgrades, replacing each secret, certificate renewal, scaling, replacing the database, rebuilding and removing an environment, and recovery. Tests check both documents against the project's settings and code. One runbook step, replacing the database password, waits to be tried in Development once it's deployed.
- **December 3:** Changed how the gateway stores its sign-in signing key, so the key can be replaced without signing every developer out.
- **December 4 and 7:** A check that no developer's prompt text ends up in any log. A tester sends a prompt containing a unique random value, and the check searches all of the environment's logs for it. The load balancer's logs arrive every 5 minutes, so the check first confirms they've caught up, and doesn't pass until they have. If it finds the value, it reports only where, never the surrounding text. Run against Development on December 7, it found both test values I knew were in the logs. It passes once Development is deployed and a tester's value turns up nowhere.

### Quality and record keeping

- About 715 automated tests: 112 Terraform tests and 603 PowerShell tests. They run on a laptop without AWS access, after every change. Five of them, which build and inspect the gateway image, run once the Claude Code version is set.
- Every test was written to fail first. Each one was then checked against deliberate mistakes to prove it catches them.
- Every Terraform change to AWS was applied only after its plan was reviewed.
- A dated changelog records every change and decision.

## What I'm working on now

- Following up with DOT Netops on internet access for our network, with test results that show where the traffic stops. See Blockers.
- Following up with the GCP team on their answers, listing what each one unblocks, so a partial reply still moves the work forward.

## Blockers

### 1. DOT Netops: outbound internet access for our network

- **Waiting since:** November 24, 2026 (request sent).
- **Done so far:** Netops connected our network to the state network. Developer traffic reaches our load balancers and gets answers.
- **Still broken:** When our servers send traffic to the internet, nothing comes back. Tests on December 1, 3, and 8 confirmed this.
- **Impact:** Our containers can't download their images or reach Google Cloud, so the gateway can't start in either environment.
- **What we need from Netops:** Confirmation that our network's internet route points to their shared services network, and that their firewall allows our address block out on HTTPS (port 443).

### 2. GCP team (Luke): Google Cloud setup and the GCP build's files

- **What we need:**
  - The Google side of the keyless sign-in from AWS (Workload Identity Federation).
  - Confirmation that no Google organization policy or security perimeter blocks that sign-in.
  - Which service accounts the gateway should use.
  - Which Claude models are enabled.
  - The GCP build's files: gateway configuration, Dockerfile, Claude Code version, and sign-in settings.
- **Impact:** Without these, the gateway can't call Claude, and its image, which is ready, can't be published. This blocks deployment of both environments.
- **Status:** The request was sent, and I'm waiting for the team's answers.

### 3. Identity provider administrators: a Development sign-in registration

- **What we need:** A second sign-in (OIDC) registration for the Development hostname, limited to testers.
- **Impact:** Blocks sign-in testing in Development.
- **Status:** The request document is written. It goes out once the GCP team tells us who manages the sign-in registrations.

## What happens after the blockers clear

1. Publish the gateway image with the Claude Code version the GCP build uses, compare their Dockerfile with ours, and copy in their managed settings, fixing what the new check flags.
2. Prove in Development that the gateway can sign in to Google Cloud from AWS, with the sign-in check that's now ready.
3. Rebuild the token-refresher image just before deploying Development. AWS's vulnerability scanner stops watching an image that hasn't run for a week, and the promotion script won't send an unwatched image to Production, so the image tested in Development has to be a fresh one. Then deploy Development, and confirm it with the environment check. Then test sign-in, models, that no prompt text reaches the logs, long responses, access control, rollback, alerts, and the Bedrock backup, and try the runbook's database password replacement.
4. Deploy Production, and confirm it with the environment check, which now includes its load balancer answering in both zones. Then run resilience tests (losing a server, a zone, or the primary database) and a restore drill.
5. Work through the go-live checklist, which includes confirming the Bedrock backup answers on every model developers get, then review after two weeks of use.

No go-live date is set yet. It depends on when the blockers clear.

## Cost

- **Today:** About $36 a month in AWS, mostly for the two idle load balancers.
- **Once both environments run:** About $275 to $293 a month in AWS. Claude usage is billed separately through Google Cloud, as it would have been for the GCP build.

## Security, in brief

- Only the state network can reach the gateway. It isn't reachable from the internet.
- No Google keys are stored. AWS issues short-lived tokens that Google trusts.
- No prompt or response content goes into any log.
- Requests are processed only in the US, on both Google Cloud and the Bedrock backup.
- Each environment encrypts its data with its own key, which we control.
- Container images are scanned continuously. Critical and High findings send an alert and block promotion to Production.

## How Kiro is being used

Kiro is an AI coding assistant that runs in my editor. On this project, I set the direction, made the decisions, reviewed the work, and ran each change against AWS. Kiro did the research, drafted the documents, and wrote the code and tests. Specifically, Kiro:

- Turned the original request, together with Anthropic's, AWS's, and Google's documentation, into the requirements, design, and build plan, and kept them current as the build settled details.
- Wrote about 2,300 lines of Terraform in 40 files, the scripts, and the roughly 650 tests, writing each test before the code it checks.
- Surveyed the AWS account and the shared network without changing anything, which answered most of the Netops questions without a meeting.
- Wrote the handoff documents for the other teams, the developer setup guide, and the runbook. Tests check their values against the project's settings, so the documents can't drift out of date.
- Diagnosed the current network blocker from AWS network logs. As a result, the Netops request names the exact missing piece.
- Kept the README and changelog up to date with every change.

The first requirements draft is dated November 9, and the AWS build started on November 23.
