# Cloud-Native Capstone Microservices

## Project Overview
### Introduction
 - This project demonstrates the design, implementation and deployment of a cloud-native microservices platform using Spring Boot and Amazon Web Services.
 - The application is decomposed into independently deployable services, with each microservice responsible for a specific application capability. Services communicate through defined API contracts and operate within a secured AWS environment.
 - The platform uses Amazon ECS Fargate to run containerized Spring Boot applications, Application Load Balancer and CloudFront to expose application endpoints, and Amazon Aurora PostgreSQL to provide persistent data storage.
 - Infrastructure provisioning and application deployment are managed through Terraform and GitHub Actions, providing repeatable infrastructure deployment and automated CI/CD workflows.
 - Beyond application deployment, the platform incorporates security controls, database connection management, observability, performance testing and a multi-region Pilot Light disaster recovery strategy.

### Objective

| Objective                                         | How the platform meets it                                                                                                   | 
|---------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------|
| **Verify every caller**                           | User tokens are checked at the edge and again in the BFF. Calls between services need both a client certificate and a token | 
| **Release safely**                                | Blue/green deployments. A new `driver-service` version must pass a health check over mTLS before it receives traffic        | 
| **Protect the database from application scaling** | RDS Proxy limits connections, and Valkey absorbs repeated reads                                                             | 
| **Survive the loss of a region**                  | Aurora replicates to Tokyo. Detection is automatic, and promotion needs human approval                                      | 
| **Make infrastructure repeatable**                | Both regions use the same Terraform code, and changes are planned on a pull request                                         | 
| **Keep long-lived credentials out of delivery**   | GitHub Actions uses OIDC, and application secrets are kept in Secrets Manager                                               |


### Feature
| Capability                                           | Endpoint on the BFF   | Access                                 |
|------------------------------------------------------|-----------------------|----------------------------------------|
| List drivers, in pages, with an optional team filter | `GET /drivers`        | Signed-in user                         |
| View one driver                                      | `GET /driver/{id}`    | Signed-in user                         |
| Add a driver                                         | `POST /driver`        | Signed-in user with the `openid` scope |
| Remove a driver                                      | `DELETE /driver/{id}` | Signed-in user with the `openid` scope |
| Check health through to `driver-service`             | `GET /driver/health`  | Public. Also used to detect an outage  |

### Technology Stack

| Concern                   | Technology                                             | Role in this platform                                                                   |
|---------------------------|--------------------------------------------------------|-----------------------------------------------------------------------------------------|
| **Application**           | Java 26, Spring Boot, Spring Security, Spring Data JPA | Two independently deployed services                                                     |
| **Compute**               | ECS on Fargate (ARM64), ECR                            | Runs containers with no hosts to patch                                                  |
| **Service communication** | ECS Service Connect, mutual TLS                        | Finds and balances calls to `driver-service`, and proves both sides' identity           |
| **Edge**                  | CloudFront, Lambda@Edge, Application Load Balancer     | HTTPS entry point, caching, early token rejection and routing                           |
| **Identity**              | Amazon Cognito, Google, OAuth 2.0 / OIDC               | One token issuer for users and services                                                 |
| **Data**                  | Aurora PostgreSQL Global Database (Serverless v2)      | System of record, replicated to Tokyo                                                   |
| **Data access**           | RDS Proxy, HikariCP, ElastiCache Serverless for Valkey | Bounds connections and reduces repeated reads                                           |
| **Network**               | VPC, NAT gateway, VPC endpoints, security groups       | Separate public, private and database subnets. Services and data have no public address |
| **Secrets and access**    | Secrets Manager, IAM roles, SSM                        | Injects secrets at task start. Operators use a private bastion host                     |
| **Observability**         | CloudWatch Logs, Container Insights, alarms            | Logs, container metrics and DR alarms                                                   |
| **Disaster recovery**     | EventBridge, Lambda, SSM Automation, SNS               | Detects an outage, asks for approval, promotes and reports                              |
| **Delivery**              | Terraform, GitHub Actions with OIDC                    | Plans, reviews and applies changes with short-lived credentials                         |

For local development, `docker-compose.yml` runs the services with Eureka for service discovery, in place of Service Connect.


## High Level Architecture 

![Project Architecture Diagram](images/Capstone-Architecting-v2.jpg)

### Microservices Architecture
***
 - The application follows a microservices architecture in which application capabilities are separated into independently deployable Spring Boot services.
 - Instead of exposing every backend service directly to external clients, the platform uses a Backend-for-Frontend (BFF) service as the primary application entry point.
 - The BFF coordinates incoming client requests and communicates with internal services through private service-to-service connectivity.
#### BFF-service
 - Repository https://github.com/anhvt13/capstone-bff-client
 - Responsibility
   - Exposing client-facing REST APIs
   - Validating incoming requests
   - Coordinating calls to internal microservices
   - Aggregating responses from backend services  
 - Design Consideration  
    - Keep the BFF focused on client-facing orchestration  
    - Avoid implementing business logic that belongs to domain services  
    - Avoid direct database access where data ownership belongs to another microservice  
   
#### Driver-service
 - Repository: https://github.com/anhvt13/capstone-driver-service
 - Responsibility
   - Exposing internal REST APIs
   - Encapsulates driver-related business operations
   - Managing its database interactions
 - Design Consideration
   - Keep Driver business logic independent of the BFF
   - Restrict access to internal network paths
   - Authenticate and authorize service-to-service communication
   - Maintain controlled database connection pooling

#### Solution - ECS Service Connect for microservices communication
 - Decision made: BFF service communicates with Driver service through native ECS Service Connect connectivity
 - Alternatives considered: 
    - AWS Cloud Map for service discovery: DNS resolves the service name to task IPs -> DNS resolution could leads to stale addresses, does not support the traffic-distribution
    - Internal ALB for traffic distribution -> introduce additional target group, health-check capabilities to maintain 
 - Advantages: Build-in services discovering and round-robin load balancing distribution without additional managed resources
 - Disadvantages: Introduces an additional managed sidecar proxy into ecs task's networking architecture
 - Trade-off:
   - Simplified service discovery, reduced need for dedicated internal load balancers
   - Additional ECS Service Connect configuration, troubleshooting becomes more complicated

### Authentication Architecture
***
 - The project implements a centralized, token-based authentication architecture using OAuth 2.0, OpenID Connect (OIDC), Amazon Cognito, and Spring Security.
 - Amazon Cognito acts as the centralized Identity Provider and Authorization Server, responsible for authenticating users and issuing access tokens and ID tokens. Spring Security integrates with Cognito to secure Spring Boot applications

#### Application-Layer Authorization
 - The architecture adopts two OAuth 2.0 grant types to address different authentication requirements:
 - Authorization Code Grant: The BFF acts as an OAuth2 server, while Amazon Cognito as authorization server handles customer authentication and token issuance.
 - Client Credentials Grant: Does not involve an interactive login or an individual user. The BFF authenticates itself as a confidential OAuth2 client using its dedicated client ID and client secret against Driver-service as OAuth2 server. Amazon Cognito issues an access token representing the BFF application, establish machine-to-machine authentication.
 
![Application-Layer Authentication architecture](images/Capstone-Authentication.jpg)

#### Solution - Google as External Identity Provider
- Decision made: Google is adopted as an external federated Identity Provider, while Amazon Cognito remains the centralized Authorization Server and identity integration layer.
- Alternatives considered: Cognito-native authentication alone 
  - Self-manage customer credential lifecycle operations
  - Limited Identity Provider Flexibility: Customers are restricted to authentication methods supported directly by the Cognito User Pool
- Advantages:
  - Simplified customer sign-in: Customers can authenticate using their existing Google account without creating and remembering another application-specific credential
  - Delegated identity verification: Google handles the authentication process, reducing the Cognito's responsibility for credential verification
  - Identity-provider flexibility: Another external identity providers can be integrated through Cognito without requiring major changes authentication architecture
- Disadvantages:
  - External-provider dependency: Google authentication introduces dependency on Google's authentication policies
  - Increased configuration complexity: Federation requires configuring Google OAuth credentials, Cognito identity-provider settings, attribute mappings, callback URLs, and allowed OAuth scopes
- Trade-off:
  - Amazon Cognito remains the application's centralized Authorization Server and token issuer
  - The architecture introduces additional configuration and operational complexity compared with Cognito-native authentication alone

#### Transport-Layer Authentication

 ![Authentication Architecture Diagram](images/Capstone-mTLS.jpg)

#### Solution - Mutual Transport Layer Security (mTLS)
- Decision made: Mutual Transport Layer Security (mTLS) is implemented to secure internal communication between backend microservices. mTLS requires both the client and server to authenticate each other using trusted certificates issued by a trusted authority can establish a connection
- Alternative considered: Plain HTTP - lack of transport encryption, mutual authentication. Increased risk of man-in-the-middle attacks
- Advantages:
  - Encrypted communication: Protects service-to-service traffic against interception and unauthorized disclosure while in transit.
  - Defense in Depth: Adds transport-level authentication to network security controls and OAuth 2.0 application-level authorization, providing multiple independent security layers
- Disadvantages:
  - Certificate Management Complexity: Requires certificate issuance, distribution, trust-store configuration, expiration monitoring, and renewal
  - Application Configuration Complexity: Requires TLS configuration within application runtimes, including keystore and truststore management, client certificate presentation, and server-side certificate validation
  - Troubleshooting Complexity: TLS handshake failures, configuration mismatches can introduce additional debugging effort
- Trade-off:
  - Stronger service-to-service authentication, encrypted transport, and defense-in-depth security layers
  - mTLS introduces additional certificate lifecycle management and application configuration complexity
- Room for improvement: Strengthen communication between CloudFront and the Application Load Balancer (ALB) with mTLS
- Outcome: Establish End-to-End Transport Security 

### Database Architecture
***
#### Solution - Leverage Amazon RDS Proxy
- Decision made: Use Amazon RDS Proxy as the database connection layer between ECS Fargate microservices and Aurora PostgreSQL Serverless
- Alternative considered: Direct Aurora Connection
  - Frequent ECS task scaling can cause repeated database connection establishment and termination, increasing connection-management overhead on Aurora.
- Advantages:
  - Connection Pooling: Reuses established database connections to reduce connection overhead
  - Failover Resilience: RDS Proxy can queue incoming requests while the writer is unavailable, then send them to the new writer once it is available, it also doesn't have to rely on the application's DNS resolution and caching behavior to find the new writer
- Disadvantages:
  - Introduces additional infrastructure cost and a network infrastructure
  - RDS Proxy must register a specific regional Aurora DB cluster as its target. Can NOT configure RDS Proxy to use the Aurora Global Database writer endpoint directly as its targets
- Trade-off:
  - Improve database connection management and failover resilience
  - Introduces additional cost and infrastructure complexity

#### Solution - Leverage Amazon ElastiCache for Valkey
- Decision made: ElastiCache for Valkey as a distributed caching layer for selected frequently accessed data
- Alternative considered: Retrieve data directly from Aurora PostgreSQL without an additional caching layer
   - Database capacity may become a bottleneck as application traffic peaks
- Advantages:
   - Low-Latency Data Access: Retrieves frequently accessed data from in-memory storage instead of repeatedly querying Aurora
   - Horizontal Scalability: Provides a shared distributed caching across horizontally ECS services scale. Reduces per-instance cache duplication
- Disadvantages:
   - Introduces additional infrastructure costs and network communication between applications and the cache
   - Requires cache invalidation and expiration strategies to prevent stale data
- Trade-off:
   - Repeated database queries can be reduced for workloads with high cache-hit rates
   - Cache invalidation, expiration (TTL), and consistency strategies must be implemented and maintained

### Disaster Recovery (DR) Architecture
***
#### Solution - Pilot Light Strategy
- Decision made: Singapore as the primary production region and Tokyo as the disaster recovery region. Provisioned most critical core resources on DR region (VPC, subnets, Aurora Global Database). Keep other resources scaled to 0 until DR is activated
- Advantages:
   - Cost-effective compare to full scaled strategy (warm standby/ active-active). Reducing cost on resource hourly charges (NAT gateway, interface endpoint, RDS proxy)
   - Well-organized infrastructure, rapidly scale up to full production capacity
- Disadvantages:
   - Higher RTO/RPO compare to full scaled strategy due to need of deploy and scale infrastructure
   - Required operate a global database failover in order to promote the secondary cluster to primary (writer)
   - Keep a single terraform source for provisioning infrastructures on multi-region require extra effort in state management in order to prevent conflicts and duplicate resources
- Trade-off:
   - Cost-effective, RTO ~ 6 mins
   - Extra effort in modular architecture and state resources management on terraform

### Infrastructure as Code
***
#### Terraform Infrastructure
- The AWS infrastructure is provisioned and managed using Terraform, enabling repeatable deployments, consistent infrastructure configuration, and version-controlled infrastructure changes
- Organized into three main Terraform projects

| Module                 | Resources                                                                                                                                                                                                          |
|------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| aws-infrastructure     | Main cloud-native infrastructure responsible for provisioning and managing application platform resources, network, compute services, databases, load balancing, security, monitoring, and supporting AWS services |
| legacy-network         | Foundational network infrastructure that provisions the required networking resources for both the primary and DR regions - including VPCs, db-subnets, security groups                                            |
| secrets-infrastructure | Responsible for managing AWS Secrets Manager resources used to securely store and manage sensitive application and infrastructure data, including TLS certificates, database credentials                           |

#### Infrastructure Design Principles
 - Modularity: Organizes infrastructure into reusable Terraform modules, separating application infrastructure, networking, database resources, security, and supporting services
 - Multi-Region support: Uses multiple AWS provider configurations to provision and manage resources across Singapore (ap-southeast-1) and Tokyo (ap-northeast-1), supporting the Aurora Global Database and regional disaster recovery architecture
 - Reusability: Stores Terraform state in Amazon S3, allowing infrastructure resources are reusable and accessed across deployment workflows
 - Security: Manage sensitive information through AWS Secrets Manager rather than hardcoding credentials or certificates into infrastructure configuration
 - Automation: Integrate Terraform operations with GitHub Actions to reduce manual deployment steps

#### Solution - GitHub Actions as CI/CD orchestration
- Using GitHub as a source code repository and GitHub Actions as CI/CD orchestration for provision entire cloud infrastructure of Capstone project  
  ![Capstone Infras Provisioning Pipeline Diagram](images/Capstone-CI-CD-Provision-Infras-Pipelines.jpg)
    
## AI-assisted Development with Claude Code
 - Claude Code is used as an engineering assistant on this repository, from specification to live testing. Its setup is version-controlled in [`.claude/`](.claude), [`CLAUDE.md`](CLAUDE.md) and [`REVIEW.md`](REVIEW.md).
 - Principle: **Claude prepares and checks, a human decides and executes.** Claude never applies Terraform, approves a promotion or merges a pull request.
 - Depth: coverage is deep for the disaster recovery work (`dr-detection/`, `dr-promotion/` and their pipelines), and light for the rest of the platform, which was mostly built before this setup.

### What is in place

| Building block           | Where                                                     | Purpose                                                                                          |
|--------------------------|-----------------------------------------------------------|--------------------------------------------------------------------------------------------------|
| Project knowledge        | `CLAUDE.md`                                               | Architecture, commands, decisions and limits, loaded in every session                            |
| Specifications and plans | `.claude/specs/`, `.claude/plans/`                        | 4 specifications and 4 implementation plans, each with human decisions recorded, and 1 test plan |
| Skill                    | `.claude/skills/provision-infras/`                        | Turns an approved plan into Terraform: write, validate, plan, hand over the apply, verify        |
| Agent                    | `.claude/agents/dr-promotion-tester.md`                   | Guides and records the live DR tests                                                             |
| Review rules             | `REVIEW.md`                                               | **Block** and **Warn** rules, used for local and pull request reviews                            |
| Review eval              | `.claude/code-review/eval/`                               | Past pull requests that measure how well the review finds real bugs                              |
| Guardrails               | `.claude/settings.json`, `.claude/hooks/`, `.claude/iam/` | Denied commands and files, a hook that blocks applies and failovers, and a read-only AWS role    |

### AI-native SDLC coverage

| Phase                   | Coverage               | What Claude does                                                                                          | What stays with a human, or is missing                                                                                                       |
|-------------------------|------------------------|-----------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------|
| Requirements and design | **Strong** (DR)        | Drafts specifications, compares options, lists risks and open decisions                                   | Every decision and approval                                                                                                                  |
| Planning                | **Strong** (DR)        | Breaks the specification into steps with stopping points and acceptance criteria                          | Approves the plan before any code is written                                                                                                 |
| Implementation          | **Strong** (DR)        | Writes Terraform, Lambda, runbook and workflow code through the skill                                     | Reviews the code and commits                                                                                                                 |
| Code review             | **Strong** (DR)        | Reviews pull requests against the `REVIEW.md` rules, and labels each inline finding **Block** or **Warn** | GitHub blocks the merge until every inline finding is resolved: a human confirms the fix or accepts the risk. Runs only when DR files change |
| Testing                 | **Partial**            | 50 unit tests for the DR code, and agent-guided live tests                                                | No automated tests for `aws-infrastructure/`, `legacy-network/` or `secrets-infrastructure/`                                                 |
| Deployment              | **Partial, by design** | Writes the pipelines, and explains plans                                                                  | Starts each DR deployment and approves `prod`                                                                                                |
| Operations              | **Light**              | Reads AWS state during tests                                                                              | No AI in monitoring or incident response. Detection and promotion run without AI                                                             |
| Continuous improvement  | **Early**              | Measures its own review quality with an eval                                                              | One baseline so far, and no tuning yet                                                                                                       |

### Validation 1: testing with an agent

Unit tests show that the code is correct. They cannot show that an alarm, an approval and a database failover work together in AWS. The `dr-promotion-tester` agent covers that gap.

 - **One source of truth:** the agent follows the [test plan](.claude/plans/db_promotion_test_plan.md), and cannot add, skip or redefine a test.
 - **Separate roles:** the user runs every command that changes AWS and gives every approval. The agent watches through a read-only role.
 - **Evidence before "pass":** a test passes only if the agent saw the evidence. Otherwise it is recorded as failed or not proven.
 - **Gates:** the real failover starts only after the safe tests pass and the user decides to go on.

**Results of the round on 2027-01-02** ([full report](.claude/reports/db_promotion_test_report.md)): 10 of 11 tests passed, and 1 is partial.

| Group                                                                                                             | Tests                   | Result                                                                                                                                           |
|-------------------------------------------------------------------------------------------------------------------|-------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------|
| Code and plan                                                                                                     | T0, T1                  | Pass                                                                                                                                             |
| The runbook stops when it should: old event, no answer, drill, second run, recovery before approval, failed start | T2, T3, T4b, T5, T6, T7 | Pass                                                                                                                                             |
| Real promotion to Tokyo                                                                                           | T8                      | **Partial.** Tokyo became the writer 10 min 10 s after the outage began, including the approval. Running the application in Tokyo was not tested |
| Second promotion refused, then return to Singapore                                                                | T9, T10                 | Pass. T10 had one deviation from the plan                                                                                                        |

The round also found problems that unit tests did not: the first way of simulating an outage did not work, and a login fault may look like a database outage. The second is still open.

### Validation 2: measuring the reviewer with an eval

An AI review that misses bugs gives false confidence, so the reviewer is tested too. The eval replays past pull requests from this repository and compares the comments with what a good reviewer should have said.

 - **Bug cases:** pull requests that introduced a bug that was fixed later. They measure how many known problems are caught.
 - **Healthy cases:** similar pull requests with no known bug. They measure noise.
 - **Human control:** the user approves every case and every run.

| Baseline, 2026-12-31               | Result                                       |
|------------------------------------|----------------------------------------------|
| Test set                           | 12 bug and 8 healthy pull requests           |
| Known findings caught              | **18 of 19**                                 |
| Likely range, given the small set  | 75% to 99%                                   |
| Comments on a healthy pull request | 3.5 on average, 0.5 of them marked important |
| Cost of a run                      | $4.57 at API prices                          |

How to read it:
 - It is a baseline, not proof. Each pull request was reviewed once, and `REVIEW.md` has changed since.
 - It measures the local `/code-review` command. The pull request job uses a different review plugin, so the score is only an estimate for it.
 - It runs by hand when the rules, the model or the cases change. It does not gate merges.

**How the two differ:** the agent checks that *the system* works. The eval checks that *the AI reviewer* works.

### Limits and next steps

| Limit                                                                                                                                  | Next step                                                                              |
|----------------------------------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------|
| The merge block covers inline findings only. A failed review leaves nothing to resolve, and administrators can bypass the branch rules | Apply the branch rules to administrators, and check that the review ran before merging |
| Pull requests outside the DR folders get no AI review                                                                                  | Extend the review job to `aws-infrastructure/` and the other projects                  |
| The Tokyo application was not tested against the promoted database                                                                     | Add it to the next test round                                                          |
| The eval is small, and review rules are not tuned yet                                                                                  | Grow to about 20 bug cases, run it twice unchanged, then change one rule at a time     |
| The tester agent has no eval of its own                                                                                                | Compare its recorded results with AWS logs on a sample of tests                        |
| The command hook matches text, so it can be bypassed by scripts                                                                        | Keep the read-only AWS role as the main barrier                                        |

## Project Onboarding
1. (Prerequisite) Execute terraform apply locally: [IAM-bootstrap-role](https://github.com/anhvt13/github-bootstrap-role/blob/main/github-actions-bootstrap-role.tf ) before trigger any Github workflows in order to provision a bootstrap-role with trusted repositories consumer
2. From AWS console, provision manually bucket named "capstone-terraform-state-249899229305-ap-southeast-1-an" as backend terraform state of whole capstone infrastructure
3. Trigger [infras-deployment-role](https://github.com/anhvt13/github-actions-infrastructure/actions/workflows/initial-infra-deployment-role.yml) workflow for provisioning the IAM assume infrastructure deployment role
4. Trigger [ecs-deployment-role](https://github.com/anhvt13/github-actions-infrastructure/actions/workflows/initial-ecs-deployment-role.yml) workflow for provisioning the IAM assume ECS deployment role
5. Trigger [legacy-network-infrastructure](https://github.com/anhvt13/capstone-infrastructure/actions/workflows/legacy-network-deployment.yml) workflow for provisioning the legacy network infrastructure - which build up vpc, subnets, database security group resources on both Primary site and DR site
6. Trigger [secret-infrastructure](https://github.com/anhvt13/capstone-infrastructure/actions/workflows/secrets-module-deployment.yml) workflow for provisioning secret manager resources - place to keep all mTLS certificates, aurora database credentials
7. Trigger [secret-bootstrap](https://github.com/anhvt13/capstone-infrastructure/actions/workflows/bootstrap-secrets.yml) workflow for pushing all secret values from github repository to secret manager
8. If this is your first time on deployment  
   8.1 From AWS console, provsion manually two ECR repositories: capstone/bff-client, capstone/driver-service  
   8.2 Trigger [BFF-service-deployment](https://github.com/anhvt13/capstone-bff-client/actions/workflows/ecs-bff-service-deployment.yml) workflow to publish latest docker image into "capstone/bff-client" ECR repository  
   8.3 Trigger [Driver-service-deployment](https://github.com/anhvt13/capstone-driver-service/actions/workflows/ecs-driver-service-deployment.yml) workflow to publish latest docker image into "capstone/driver-service" ECR repository  
   8.4 Update these [bff-image-uri](https://github.com/anhvt13/capstone-infrastructure/blob/main/aws-infrastructure/variables.tf#L129), [driver-image-uri](https://github.com/anhvt13/capstone-infrastructure/blob/main/aws-infrastructure/variables.tf#L123) as ECS task definition input parameters
9. Trigger [infrastructure-deployment](https://github.com/anhvt13/capstone-infrastructure/actions/workflows/infrastructure-deployment.yml) workflow for provision Capstone Application's infrastructure on ap-southeast-1 as Primary site and ap-northeast-1 as DR site
