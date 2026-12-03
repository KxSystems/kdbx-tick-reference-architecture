// components/deploy/component.q — manifest (pure data, one definition per line)
//
// Deployment templates: Dockerfiles, a Compose stack with one profile per component, a Helm
// chart whose blocks are gated by components.<name>.enabled, and AWS Terraform. This is a
// packaging layer grouped by the component it packages, not a runtime component: it adds no
// process, extends nothing, and is excluded from `startup.sh -c all` (the launcher skips it).
.comp.name:`deploy;
.comp.requires:`symbol$();
.comp.processes:`symbol$();
.comp.overrides:`symbol$();
.comp.extends:`symbol$();
.comp.env:`symbol$();
.comp.tiers:`symbol$();
.comp.version:"0.1.0";
.comp.core:"1.0.0";
.comp.modules:`symbol$();
.comp.writers:`symbol$();
.comp.owns:`symbol$();
