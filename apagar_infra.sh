#!/bin/bash
# =====================================================================
#  Remove TUDO o que o criar_infra.sh criou (cobrança zero).
#  Rode no AWS CloudShell, na mesma região:  bash apagar_infra.sh
#  IRREVERSÍVEL: apaga as 3 VMs (e os discos), o Elastic IP, a VPC e a chave.
# =====================================================================
set -uo pipefail
PREFIXO="projeto-redes"
export AWS_DEFAULT_REGION="${AWS_REGION:-$(aws configure get region)}"
passo() { echo; echo ">>> $*"; }

VPC=$(aws ec2 describe-vpcs --filters Name=tag:Name,Values=${PREFIXO}-vpc \
  --query 'Vpcs[0].VpcId' --output text)
if [[ "$VPC" == "None" || -z "$VPC" ]]; then echo "VPC ${PREFIXO}-vpc não encontrada. Nada a apagar."; exit 0; fi
passo "VPC: $VPC"

passo "Encerrando as instâncias"
IDS=$(aws ec2 describe-instances --filters Name=vpc-id,Values=$VPC \
  Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[].Instances[].InstanceId' --output text)
if [[ -n "$IDS" ]]; then
  aws ec2 terminate-instances --instance-ids $IDS > /dev/null
  aws ec2 wait instance-terminated --instance-ids $IDS
  echo "Encerradas: $IDS"
fi

passo "Liberando Elastic IP"
for A in $(aws ec2 describe-addresses --filters Name=tag:Name,Values=${PREFIXO}-eip-proxy \
    --query 'Addresses[].AllocationId' --output text); do
  ASSOC=$(aws ec2 describe-addresses --allocation-ids $A --query 'Addresses[0].AssociationId' --output text)
  [[ "$ASSOC" != "None" ]] && aws ec2 disassociate-address --association-id $ASSOC
  aws ec2 release-address --allocation-id $A && echo "Liberado: $A"
done

passo "Apagando interfaces de rede restantes"
for E in $(aws ec2 describe-network-interfaces --filters Name=vpc-id,Values=$VPC \
    --query 'NetworkInterfaces[].NetworkInterfaceId' --output text); do
  aws ec2 delete-network-interface --network-interface-id $E && echo "Apagada: $E"
done

passo "Apagando Security Groups"
for G in $(aws ec2 describe-security-groups --filters Name=vpc-id,Values=$VPC \
    --query "SecurityGroups[?GroupName!='default'].GroupId" --output text); do
  # remove as regras que referenciam outros grupos antes de apagar
  aws ec2 revoke-security-group-ingress --group-id $G --ip-permissions \
    "$(aws ec2 describe-security-groups --group-ids $G --query 'SecurityGroups[0].IpPermissions' --output json)" > /dev/null 2>&1
done
for G in $(aws ec2 describe-security-groups --filters Name=vpc-id,Values=$VPC \
    --query "SecurityGroups[?GroupName!='default'].GroupId" --output text); do
  aws ec2 delete-security-group --group-id $G && echo "Apagado: $G"
done

passo "Apagando sub-rede, rotas e Internet Gateway"
for A in $(aws ec2 describe-route-tables --filters Name=vpc-id,Values=$VPC \
    --query 'RouteTables[].Associations[?!Main].RouteTableAssociationId' --output text); do
  aws ec2 disassociate-route-table --association-id $A
done
for R in $(aws ec2 describe-route-tables --filters Name=vpc-id,Values=$VPC \
    --query 'RouteTables[?Associations[0].Main!=`true`].RouteTableId' --output text); do
  aws ec2 delete-route-table --route-table-id $R && echo "Apagada: $R"
done
for S in $(aws ec2 describe-subnets --filters Name=vpc-id,Values=$VPC --query 'Subnets[].SubnetId' --output text); do
  aws ec2 delete-subnet --subnet-id $S && echo "Apagada: $S"
done
for I in $(aws ec2 describe-internet-gateways --filters Name=attachment.vpc-id,Values=$VPC \
    --query 'InternetGateways[].InternetGatewayId' --output text); do
  aws ec2 detach-internet-gateway --internet-gateway-id $I --vpc-id $VPC
  aws ec2 delete-internet-gateway --internet-gateway-id $I && echo "Apagado: $I"
done

passo "Apagando a VPC"
aws ec2 delete-vpc --vpc-id $VPC && echo "Apagada: $VPC"

passo "Apagando o par de chaves"
aws ec2 delete-key-pair --key-name ${PREFIXO}-chave && echo "Apagado: ${PREFIXO}-chave"

passo "Conferência final"
echo "Instâncias ativas:  $(aws ec2 describe-instances --filters Name=instance-state-name,Values=pending,running,stopping,stopped --query 'length(Reservations[].Instances[])' --output text)"
echo "Elastic IPs:        $(aws ec2 describe-addresses --query 'length(Addresses)' --output text)"
echo "Volumes EBS:        $(aws ec2 describe-volumes --query 'length(Volumes)' --output text)"
echo "VPC do projeto:     $(aws ec2 describe-vpcs --filters Name=tag:Name,Values=${PREFIXO}-vpc --query 'length(Vpcs)' --output text)"
echo
echo "APAGADO. Para subir de novo: bash criar_infra.sh"
