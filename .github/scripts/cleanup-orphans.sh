#!/usr/bin/env bash
# Delete AWS resources with fixed names that exist in the account but are NOT
# in Terraform state (left over from failed runs). Anything Terraform already
# tracks is skipped, so this is safe to run before every apply.
# Run from infra_terraform/ after `terraform init`.
set -uo pipefail

PROJECT=$(sed -nE 's/^[[:space:]]*project_tag[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' terraform.tfvars 2>/dev/null | head -1)
PROJECT=${PROJECT:-customer-learn-patch-asg-ad}
echo "Project tag: $PROJECT"

STATE=$(terraform state list 2>/dev/null || true)
in_state() { grep -qxF "$1" <<<"$STATE"; }

delete_instance_profile() { # <tf address> <name>
  local addr=$1 name=$2
  in_state "$addr" && { echo "skip $name (in state)"; return; }
  aws iam get-instance-profile --instance-profile-name "$name" >/dev/null 2>&1 || return
  echo "Deleting orphaned instance profile $name"
  for r in $(aws iam get-instance-profile --instance-profile-name "$name" --query 'InstanceProfile.Roles[].RoleName' --output text); do
    aws iam remove-role-from-instance-profile --instance-profile-name "$name" --role-name "$r"
  done
  aws iam delete-instance-profile --instance-profile-name "$name"
}

delete_role() { # <tf address> <name>
  local addr=$1 name=$2
  in_state "$addr" && { echo "skip $name (in state)"; return; }
  aws iam get-role --role-name "$name" >/dev/null 2>&1 || return
  echo "Deleting orphaned IAM role $name"
  for p in $(aws iam list-instance-profiles-for-role --role-name "$name" --query 'InstanceProfiles[].InstanceProfileName' --output text); do
    aws iam remove-role-from-instance-profile --instance-profile-name "$p" --role-name "$name"
  done
  for arn in $(aws iam list-attached-role-policies --role-name "$name" --query 'AttachedPolicies[].PolicyArn' --output text); do
    aws iam detach-role-policy --role-name "$name" --policy-arn "$arn"
  done
  for p in $(aws iam list-role-policies --role-name "$name" --query 'PolicyNames[]' --output text); do
    aws iam delete-role-policy --role-name "$name" --policy-name "$p"
  done
  aws iam delete-role --role-name "$name"
}

delete_ssm_document() { # <tf address> <name>
  local addr=$1 name=$2
  in_state "$addr" && { echo "skip $name (in state)"; return; }
  aws ssm describe-document --name "$name" >/dev/null 2>&1 || return
  echo "Deleting orphaned SSM document $name"
  for id in $(aws ssm list-associations --association-filter-list "key=Name,value=$name" --query 'Associations[].AssociationId' --output text); do
    aws ssm delete-association --association-id "$id"
  done
  aws ssm delete-document --name "$name"
}

deregister_patch_group() { # <tf address> <patch group>
  local addr=$1 group=$2
  in_state "$addr" && { echo "skip patch group $group (in state)"; return; }
  for bid in $(aws ssm describe-patch-groups --filters "Key=NAME_PREFIX,Values=$group" \
      --query "Mappings[?PatchGroup=='$group'].BaselineIdentity.BaselineId" --output text); do
    echo "Deregistering baseline $bid from patch group $group"
    aws ssm deregister-patch-baseline-for-patch-group --baseline-id "$bid" --patch-group "$group"
  done
}

delete_patch_baselines() { # <tf address> <name>  (duplicate names are allowed, so delete all matches)
  local addr=$1 name=$2
  in_state "$addr" && { echo "skip baseline $name (in state)"; return; }
  for bid in $(aws ssm describe-patch-baselines --filters "Key=NAME_PREFIX,Values=$name" \
      --query "BaselineIdentities[?BaselineName=='$name'].BaselineId" --output text); do
    echo "Deleting orphaned patch baseline $name ($bid)"
    aws ssm delete-patch-baseline --baseline-id "$bid"
  done
}

delete_maintenance_windows() { # <tf address> <name>  (also removes its targets and tasks)
  local addr=$1 name=$2
  in_state "$addr" && { echo "skip maintenance window $name (in state)"; return; }
  for wid in $(aws ssm describe-maintenance-windows --filters "Key=Name,Values=$name" \
      --query 'WindowIdentities[].WindowId' --output text); do
    echo "Deleting orphaned maintenance window $name ($wid)"
    aws ssm delete-maintenance-window --window-id "$wid" >/dev/null
  done
}

delete_asg() { # <tf address> <name>
  local addr=$1 name=$2
  in_state "$addr" && { echo "skip ASG $name (in state)"; return; }
  [ -n "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$name" --query 'AutoScalingGroups[].AutoScalingGroupName' --output text)" ] || return
  echo "Deleting orphaned ASG $name (terminates its instances)"
  aws autoscaling delete-auto-scaling-group --auto-scaling-group-name "$name" --force-delete
  for _ in $(seq 1 60); do
    [ -z "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$name" --query 'AutoScalingGroups[].AutoScalingGroupName' --output text)" ] && return
    sleep 10
  done
  echo "WARNING: ASG $name still deleting after 10 minutes"
}

delete_alb() { # <tf address> <name>
  local addr=$1 name=$2
  in_state "$addr" && { echo "skip ALB $name (in state)"; return; }
  local arn
  arn=$(aws elbv2 describe-load-balancers --names "$name" --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null) || return
  echo "Deleting orphaned ALB $name"
  aws elbv2 delete-load-balancer --load-balancer-arn "$arn"
  aws elbv2 wait load-balancers-deleted --load-balancer-arns "$arn"
}

delete_target_group() { # <tf address> <name>
  local addr=$1 name=$2
  in_state "$addr" && { echo "skip target group $name (in state)"; return; }
  local arn
  arn=$(aws elbv2 describe-target-groups --names "$name" --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null) || return
  echo "Deleting orphaned target group $name"
  aws elbv2 delete-target-group --target-group-arn "$arn"
}

# Order matters: things that reference others go first.
delete_asg                 aws_autoscaling_group.windows             "${PROJECT}-windows-asg"
delete_alb                 aws_lb.main                               "${PROJECT}-alb"
delete_target_group        aws_lb_target_group.windows               "${PROJECT}-tg"

delete_ssm_document        aws_ssm_document.ad_join                  "${PROJECT}-ad-domain-join"
delete_maintenance_windows aws_ssm_maintenance_window.patch          "${PROJECT}-patch-window"
deregister_patch_group     'aws_ssm_patch_group.ubuntu[0]'             "Linux-Production"
deregister_patch_group     aws_ssm_patch_group.windows               "Windows-Production"
delete_patch_baselines     'aws_ssm_patch_baseline.ubuntu[0]'          "${PROJECT}-ubuntu-baseline"
delete_patch_baselines     aws_ssm_patch_baseline.windows            "${PROJECT}-windows-baseline"

delete_instance_profile    aws_iam_instance_profile.ec2_ssm_ad       "${PROJECT}-ec2-ssm-ad-profile"
delete_instance_profile    'aws_iam_instance_profile.ec2_ssm_linux[0]' "${PROJECT}-ec2-ssm-linux-profile"
delete_instance_profile    aws_iam_instance_profile.ssm_profile      "${PROJECT}-ssm-profile"
delete_role                aws_iam_role.ec2_ssm_ad                   "${PROJECT}-ec2-ssm-ad-role"
delete_role                'aws_iam_role.ec2_ssm_linux[0]'             "${PROJECT}-ec2-ssm-linux-role"
delete_role                aws_iam_role.ssm_role                     "${PROJECT}-ssm-role"
delete_role                aws_iam_role.asg_state_change_lambda      "customer-asg-state-change-lambda-role"
delete_role                aws_iam_role.cfn_update_lambda            "SR-poc-update-stack-lambda-role"

echo "Orphan cleanup finished"
